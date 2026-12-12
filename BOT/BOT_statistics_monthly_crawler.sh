#!/bin/bash

# BOT Statistics Fetcher
# Fetches observations from the Bank of Thailand Statistics API and keeps a
# local per-series JSON file (SERIESCODE.json) up to date.
#
# Usage: ./bot_stat_fetch.sh SERIESCODE [SERIESCODE ...]

if [ "$#" -eq 0 ]; then
    echo "Usage: $0 SERIESCODE [SERIESCODE ...]"
    echo "Example: $0 PF00000000Q00232"
    exit 1
fi

# --- Config ---
API_KEY_FILE="$HOME/.config/bot_api/credentials_stat"   # use a different file here if this API has its own key
DATA_DIR="/home/tsaris/Documents/Git/quotes-crawler/BOT"
LOG_FILE="${DATA_DIR}/BOT_stat_crawler.log"
BASE_URL="https://gateway.api.bot.or.th/observations/"
DEFAULT_START_PERIOD="1990-01-01"  # used only on the first run for a series; adjust to taste
WINDOW_DAYS=0                      # 0 = one request for the whole range; set e.g. 31 if the API rejects long ranges
CALL_LIMIT=200                     # assumed rate limit: 200 calls/hour, shared across all series
CALL_WINDOW_SECONDS=3600
call_count=0
LOOKBACK_MONTHS=3	# re-fetch this many months before the last saved one, to catch revisions

mkdir -p "$DATA_DIR"

# --- Log to both terminal and the log file ---
exec > >(tee -a "$LOG_FILE") 2>&1

echo "=== $(date '+%F %T') - Starting fetch for: $* ==="

# --- Check dependencies ---
if ! command -v jq &> /dev/null; then
    echo "Error: jq is required but not installed."
    exit 1
fi

# --- Load API key (shared across all series) ---
if [ ! -f "$API_KEY_FILE" ]; then
    echo "Error: API key file not found at $API_KEY_FILE"
    echo "Create it with:"
    echo "  mkdir -p ~/.config/bot_api && chmod 700 ~/.config/bot_api"
    echo "  printf '%s' 'YOUR_API_KEY' > ~/.config/bot_api/credentials"
    echo "  chmod 600 ~/.config/bot_api/credentials"
    exit 1
fi
API_KEY=$(tr -d '[:space:]' < "$API_KEY_FILE")

# --- Pause until the rate-limit window resets, with a countdown ---
wait_for_rate_limit() {
    local remaining=$((CALL_WINDOW_SECONDS / 60))
    echo "Rate limit reached ($CALL_LIMIT calls). Pausing for $remaining minute(s)..."
    while [ "$remaining" -gt 0 ]; do
        echo "  ...resuming in $remaining minute(s)"
        sleep 60
        remaining=$((remaining - 1))
    done
    echo "Resuming."
    call_count=0
}

# --- Fetch one window and merge it into the local file ---
fetch_window() {
    local window_start="$1"
    local window_end="$2"

    echo "Requesting $SERIES_CODE from $window_start to $window_end..."

    local response
    response=$(curl -s --request GET \
        --url "${BASE_URL}?series_code=${SERIES_CODE}&start_period=${window_start}&end_period=${window_end}" \
        --header 'Accept: application/json' \
        --header "Authorization: ${API_KEY}")

    if ! echo "$response" | jq empty 2>/dev/null; then
        echo "Error: API did not return valid JSON."
        echo "$response"
        return 1
    fi

    # BOT error payload: {"httpCode": ..., "moreInformation": [{"message": ...}]}
    if echo "$response" | jq -e 'has("httpCode")' > /dev/null 2>&1; then
        echo "API error: $(echo "$response" | jq -r '.moreInformation[].message')"
        return 1
    fi

    if ! echo "$response" | jq -e '.result.series' > /dev/null 2>&1; then
        echo "Error: unexpected response shape (no result.series):"
        echo "$response" | head -c 500
        echo
        return 1
    fi

    local fetched
    fetched=$(echo "$response" | jq '
        def month_end:
            if test("^[0-9]{4}-[0-9]{2}$") then
                (.[0:4] | tonumber) as $y | (.[5:7] | tonumber) as $m
                | (if $m == 12 then $y + 1 else $y end) as $ny
                | (if $m == 12 then 1 else $m + 1 end) as $nm
                | ("\($ny)-\($nm | tostring | if length == 1 then "0" + . else . end)-01T00:00:00Z"
                   | fromdateiso8601 - 86400 | strftime("%Y-%m-%d"))
            elif test("^[0-9]{4}-[0-9]{2}-[0-9]{2}") then .[0:10]
            else . end;

        [.result.series[]? | .observations[]?
         | (.value | tonumber?) as $v | select($v != null)
         | {date: (.period_start | month_end), value: $v}]
    ')

    local fetched_count
    fetched_count=$(echo "$fetched" | jq 'length')

    if [ "$fetched_count" -eq 0 ]; then
        echo "No entries returned for this window."
        return 0
    fi

    echo "Fetched $fetched_count entries."

    # Fetched entries come first so revised values overwrite older saved ones
    if [ -f "$LOCAL_FILE" ]; then
        jq --argjson fetched "$fetched" '
            ($fetched + .) | unique_by(.date)
        ' "$LOCAL_FILE" > "${LOCAL_FILE}.tmp" && mv "${LOCAL_FILE}.tmp" "$LOCAL_FILE"
    else
        echo "$fetched" | jq 'unique_by(.date)' > "$LOCAL_FILE"
    fi
}

# --- Process one series ---
process_series() {
    SERIES_CODE="$1"
    LOCAL_FILE="${DATA_DIR}/${SERIES_CODE}.json"

    echo "--- $SERIES_CODE ---"

    local start_period=""
    if [ -f "$LOCAL_FILE" ]; then
        local last_date
        last_date=$(jq -r '[.[] | .date] | sort | .[-1] // empty' "$LOCAL_FILE")
        if [[ "$last_date" =~ ^[0-9]{4}-[0-9]{2} ]]; then
            start_period="${last_date:0:7}-01"   # re-fetch from the first of the last saved month
            echo "Local file found ($LOCAL_FILE). Last saved date: $last_date -> fetching from $start_period"
        else
            echo "Warning: could not read last saved date ('$last_date'); refetching from default start."
        fi
    fi
    
    if [ -n "$start_period" ] && [ "$LOOKBACK_MONTHS" -gt 0 ]; then
        start_period=$(date -d "${start_period:0:7}-01 -${LOOKBACK_MONTHS} months" +%F)
        echo "Looking back $LOOKBACK_MONTHS month(s) to pick up revisions: $start_period"
    fi

    if [ -z "$start_period" ]; then
        start_period="$DEFAULT_START_PERIOD"
        echo "Fetching from default start date: $start_period"
    fi

    local end_period
    end_period=$(date +%F)  # change to: date -d "yesterday" +%F  to exclude today

    if [[ "$start_period" > "$end_period" ]]; then
        echo "Already up to date."
        return 0
    fi

    local current_start="$start_period"
    while [[ "$current_start" < "$end_period" || "$current_start" == "$end_period" ]]; do
        local window_end="$end_period"
        if [ "$WINDOW_DAYS" -gt 0 ]; then
            window_end=$(date -d "$current_start +$((WINDOW_DAYS - 1)) days" +%F)
            if [[ "$window_end" > "$end_period" ]]; then
                window_end="$end_period"
            fi
        fi

        fetch_window "$current_start" "$window_end" || exit 1
        call_count=$((call_count + 1))

        current_start=$(date -d "$window_end +1 day" +%F)

        if [ "$call_count" -ge "$CALL_LIMIT" ]; then
            wait_for_rate_limit
        else
            sleep 1
        fi
    done

    if [ -f "$LOCAL_FILE" ]; then
        echo "Done with $SERIES_CODE. $LOCAL_FILE now has $(jq 'length' "$LOCAL_FILE") entries."
    else
        echo "Done with $SERIES_CODE. No data was returned, so no file was created."
    fi
}

# --- Run for every series code passed on the command line ---
for series_arg in "$@"; do
    process_series "$series_arg"
done

echo "=== $(date '+%F %T') - All series complete ==="
