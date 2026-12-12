#!/bin/bash

# Build a base-100 accumulation index from a monthly interest-rate series.
# Input values are annual rates in percent: [{"date": "YYYY-MM-DD", "value": 1.67}, ...]
#
# Usage: ./rate_to_index.sh RATE_FILE [INDEX_FILE]
# Example: ./rate_to_index.sh ~/bot_stat_data/FMRTINTM00347.json

RATE_FILE="$1"
INDEX_FILE="${2:-${RATE_FILE%.json}_index.json}"
BASE=100

if [ -z "$RATE_FILE" ] || [ ! -f "$RATE_FILE" ]; then
    echo "Usage: $0 RATE_FILE [INDEX_FILE]"
    exit 1
fi

if ! command -v jq &> /dev/null; then
    echo "Error: jq is required but not installed."
    exit 1
fi

jq --argjson base "$BASE" '
    def epoch: . + "T00:00:00Z" | fromdateiso8601;

    # Keep only rows with a numeric rate, in date order
    [.[] | (.value | tonumber?) as $v | select($v != null) | {date: .date, rate: $v}]
    | sort_by(.date) as $rows
    | [ foreach $rows[] as $r (
            {prev: null, idx: $base};
            if .prev == null
            then {prev: $r.date, idx: $base}
            else {prev: $r.date,
                  idx: (.idx * (1 + $r.rate / 100
                                    * ((($r.date | epoch) - (.prev | epoch)) / 86400)
                                    / 365))}
            end;
            {date: $r.date, value: ((.idx * 1000000 | round) / 1000000)}
        ) ]
' "$RATE_FILE" > "${INDEX_FILE}.tmp" && mv "${INDEX_FILE}.tmp" "$INDEX_FILE" \
    || { echo "Error: failed to build index"; rm -f "${INDEX_FILE}.tmp"; exit 1; }

echo "$INDEX_FILE: $(jq 'length' "$INDEX_FILE") entries, latest $(jq -c '.[-1]' "$INDEX_FILE")"
