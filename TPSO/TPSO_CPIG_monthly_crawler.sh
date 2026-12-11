#!/bin/bash

# TPSO CPI Fetcher
# Fetches monthly CPI (region/type TG) from the TPSO API and keeps one local
# JSON file per series, with CE month-end dates for Portfolio Performance:
#   [{"date": "2025-10-31", "value": 109.87}, ...]
#
# Usage: ./tpso_cpi_fetch.sh

# --- Config ---
API_URL="https://index-api.tpso.go.th/OpenApi/Cpig/Month"
TYPE="TG"
YEAR_BASE=2566
COMMODITIES=("00000" "93000")      # 00000 = headline CPI, 93000 = core CPI
FIRST_YEAR_BE=2519                 # first available data: BE 2519, month 1
FIRST_MONTH=1
DATA_DIR="$HOME/tpso_cpi_data"
LOG_FILE="${DATA_DIR}/TPSO_cpi_crawler.log"
REQUEST_DELAY=0.5                  # seconds between requests

mkdir -p "$DATA_DIR"

# --- Log to both terminal and the log file ---
exec > >(tee -a "$LOG_FILE") 2>&1

echo "=== $(date '+%F %T') - Starting TPSO CPI fetch (type $TYPE, base $YEAR_BASE) ==="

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

# --- Fetch one month (BE year, month). Returns 0 = saved, 2 = no data, 1 = error ---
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
        echo "Error: HTTP $http_code for BE $by-$bm"
        echo "$response" | head -c 500
        echo
        return 1
    fi

    if ! echo "$response" | jq empty 2>/dev/null; then
        echo "Error: API did not return valid JSON for BE $by-$bm."
        echo "$response" | head -c 500
        echo
        return 1
    fi

    local rows
    rows=$(echo "$response" | jq 'if type == "array" then . elif (.data? | type) == "array" then .data else empty end')
    if [ -z "$rows" ]; then
        echo "Error: unexpected response shape for BE $by-$bm:"
        echo "$response" | head -c 500
        echo
        return 1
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
            echo "  (no entry for series $code in BE $by-$bm)"
        fi
    done

    if [ "$saved" -eq 0 ]; then
        return 2
    fi
    echo "BE $by-$bm: saved $saved entries."
    return 0
}

# --- Work out where to resume: the earliest last-saved month across all series ---
resume=1
min_last=""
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

end_y=$(( $(date +%Y) + 543 ))
end_m=$(( 10#$(date +%m) ))

# --- Walk month by month ---
y=$start_y
m=$start_m
while (( y * 12 + m <= end_y * 12 + end_m )); do
    fetch_month "$y" "$m"
    rc=$?

    if [ "$rc" -eq 0 ]; then
        seen_data=1
    elif [ "$rc" -eq 2 ]; then
        if [ "$seen_data" -eq 1 ]; then
            echo "No data for BE $y-$m (probably not published yet). Stopping."
            break
        else
            echo "No data for BE $y-$m, skipping."
        fi
    else
        exit 1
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
        echo "$file: not created (no data returned)"
    fi
done

echo "=== $(date '+%F %T') - Done ==="
