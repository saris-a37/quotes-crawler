#!/bin/bash

# CMC100 Index Fetcher
# Fetches daily CoinMarketCap 100 Index values and keeps a local JSON file up to date:
#   [{"date": "2024-01-01", "value": 100.0}, ...]
#
# Usage: ./cmc100_fetch.sh

# --- Config ---
API_KEY_FILE="$HOME/.config/cmc_api/credentials"   # ignored if CMC_PRO_API_KEY is set in the environment
DATA_DIR="/home/tsaris/Documents/Git/quotes-crawler/CMC"
LOCAL_FILE="${DATA_DIR}/CMC100.json"
LOG_FILE="${DATA_DIR}/CMC100_crawler.log"
BASE_URL="https://pro-api.coinmarketcap.com/v3/index/cmc100-historical"
DEFAULT_START_PERIOD="2024-01-01"  # CMC100 base date (level 100); used only on the first run
WINDOW_DAYS=10                     # the API returns at most 10 points when time_start and time_end are both given
REQUEST_DELAY=2.5                  # seconds between requests, to stay under per-minute rate limits
MAX_RETRIES=3                      # retries on HTTP 429 (rate limited)
RETRY_WAIT=60                      # seconds to wait before each retry

mkdir -p "$DATA_DIR"

# --- Log to both terminal and the log file ---
exec > >(tee -a "$LOG_FILE") 2>&1

echo "=== $(date '+%F %T') - Starting CMC100 fetch ==="

if ! command -v jq &> /dev/null; then
    echo "Error: jq is required but not installed."
    exit 1
fi

# --- Load API key: environment variable first, then the credentials file ---
if [ -n "$CMC_PRO_API_KEY" ]; then
    API_KEY="$CMC_PRO_API_KEY"
elif [ -f "$API_KEY_FILE" ]; then
    API_KEY=$(tr -d '[:space:]' < "$API_KEY_FILE")
else
    echo "Error: no API key found (CMC_PRO_API_KEY is unset and $API_KEY_FILE does not exist)."
    echo "Create the file with:"
    echo "  mkdir -p ~/.config/cmc_api && chmod 700 ~/.config/cmc_api"
    echo "  install -m 600 /dev/null ~/.config/cmc_api/credentials"
    echo "  read -rsp 'Paste the CMC API key: ' key; echo; printf '%s' \"\$key\" > ~/.config/cmc_api/credentials; unset key"
    exit 1
fi

# --- Fetch one window (<=10 days) and merge it into the local file ---
fetch_window() {
    local window_start="$1"
    local window_end="$2"

    local ts_start ts_end
    ts_start=$(date -u -d "$window_start 00:00:00" +%s)
    ts_end=$(date -u -d "$window_end 00:00:00" +%s)

    echo "Requesting CMC100 from $window_start to $window_end..."

    local response http_code attempt=0
    while true; do
        response=$(curl -s --max-time 30 -w '\n%{http_code}' -G "$BASE_URL" \
            --data-urlencode "time_start=${ts_start}" \
            --data-urlencode "time_end=${ts_end}" \
            --data-urlencode "count=${WINDOW_DAYS}" \
            --data-urlencode "interval=daily" \
            -H "X-CMC_PRO_API_KEY: ${API_KEY}" \
            -H "Accept: application/json")
        http_code="${response##*$'\n'}"
        response="${response%$'\n'*}"

        if [ "$http_code" = "429" ] && [ "$attempt" -lt "$MAX_RETRIES" ]; then
            attempt=$((attempt + 1))
            echo "Rate limited (HTTP 429). Waiting ${RETRY_WAIT}s before retry $attempt/$MAX_RETRIES..."
            sleep "$RETRY_WAIT"
            continue
        fi
        break
    done

    if ! echo "$response" | jq empty 2>/dev/null; then
        echo "Error: API did not return valid JSON (HTTP $http_code)."
        echo "$response" | head -c 500
        echo
        return 1
    fi

    # CMC error payload: {"status": {"error_code": ..., "error_message": "..."}}
    local err_code
    err_code=$(echo "$response" | jq -r '.status.error_code // 0')
    if [ "$err_code" != "0" ]; then
        echo "API error: $(echo "$response" | jq -r '.status.error_message // "unknown error"')"
        return 1
    fi

    if [[ ! "$http_code" =~ ^2 ]]; then
        echo "Error: HTTP $http_code"
        echo "$response" | head -c 500
        echo
        return 1
    fi

    if ! echo "$response" | jq -e '.data | type == "array"' > /dev/null 2>&1; then
        echo "Error: unexpected response shape (no data array):"
        echo "$response" | head -c 500
        echo
        return 1
    fi

    # Date = update_time rounded to the nearest UTC midnight, so a quote stamped
    # 23:59:58 on the 1st still lands on the 2nd, the day it was requested for.
    local fetched
    fetched=$(echo "$response" | jq '
        [.data[] | (.value | tonumber?) as $v | select($v != null)
         | {date: (.update_time | sub("\\.[0-9]+"; "") | fromdateiso8601 + 43200 | strftime("%Y-%m-%d")),
            value: $v}]
    ')

    local fetched_count expected
    fetched_count=$(echo "$fetched" | jq 'length')
    expected=$(( (ts_end - ts_start) / 86400 + 1 ))

    if [ "$fetched_count" -lt "$expected" ] && [[ "$window_end" < "$(date -u +%F)" ]]; then
        echo "Warning: expected $expected entries for $window_start..$window_end but got $fetched_count"
    fi

    if [ "$fetched_count" -eq 0 ]; then
        echo "No entries returned for this window."
        return 0
    fi

    echo "Fetched $fetched_count entries."

    # Fetched entries come first so fresh values overwrite older saved ones
    if [ -f "$LOCAL_FILE" ]; then
        jq --argjson fetched "$fetched" '
            ($fetched + .) | unique_by(.date)
        ' "$LOCAL_FILE" > "${LOCAL_FILE}.tmp" && mv "${LOCAL_FILE}.tmp" "$LOCAL_FILE"
    else
        echo "$fetched" | jq 'unique_by(.date)' > "$LOCAL_FILE"
    fi
}

# --- Determine the overall range ---
start_period=""
if [ -f "$LOCAL_FILE" ]; then
    last_date=$(jq -r '[.[].date] | sort | .[-1] // empty' "$LOCAL_FILE")
    if [[ "$last_date" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
        start_period="$last_date"
        echo "Local file found ($LOCAL_FILE). Fetching from last saved date: $start_period"
    else
        echo "Warning: could not read last saved date ('$last_date'); refetching from default start."
    fi
fi

if [ -z "$start_period" ]; then
    start_period="$DEFAULT_START_PERIOD"
    echo "Fetching from default start date: $start_period"
fi

end_period=$(date -u +%F)

if [[ "$start_period" > "$end_period" ]]; then
    echo "Already up to date."
    exit 0
fi

# --- Walk the range in 10-day windows ---
current_start="$start_period"
while [[ "$current_start" < "$end_period" || "$current_start" == "$end_period" ]]; do
    window_end=$(date -u -d "$current_start +$((WINDOW_DAYS - 1)) days" +%F)
    if [[ "$window_end" > "$end_period" ]]; then
        window_end="$end_period"
    fi

    fetch_window "$current_start" "$window_end" || exit 1

    current_start=$(date -u -d "$window_end +1 day" +%F)
    sleep "$REQUEST_DELAY"
done

if [ -f "$LOCAL_FILE" ]; then
    echo "Done. $LOCAL_FILE now has $(jq 'length' "$LOCAL_FILE") entries, latest $(jq -c '.[-1]' "$LOCAL_FILE")"
else
    echo "Done. No data was returned, so no file was created."
fi
echo "=== $(date '+%F %T') - Finished ==="
