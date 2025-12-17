#!/bin/bash

# Read JSON input from stdin
input=$(cat)

# Extract model information
model_name=$(echo "$input" | jq -r '.model.id // "unknown"')

# Extract directory information
cwd=$(echo "$input" | jq -r '.workspace.current_dir')

# Get git branch if in a git repo (using -C to avoid cd)
branch=$(git -C "$cwd" branch --show-current 2>/dev/null)

# Get basename of directory
dir_name=$(basename "$cwd")

# ============================================
# OS DETECTION
# ============================================
if [[ "$OSTYPE" == "darwin"* ]]; then
    IS_MACOS=true
else
    IS_MACOS=false
fi

# Cross-platform date parsing: ISO timestamp to epoch
# Args: $1 = cleaned ISO timestamp (no TZ suffix)
parse_iso_to_epoch() {
    local ts_clean="$1"
    if $IS_MACOS; then
        TZ=UTC date -j -f "%Y-%m-%dT%H:%M:%S" "$ts_clean" "+%s" 2>/dev/null
    else
        TZ=UTC date -d "$ts_clean" "+%s" 2>/dev/null
    fi
}

# Cross-platform date formatting from epoch
# Args: $1 = epoch, $2 = format string
format_from_epoch() {
    local epoch="$1"
    local fmt="$2"
    if $IS_MACOS; then
        date -r "$epoch" "$fmt" 2>/dev/null
    else
        date -d "@$epoch" "$fmt" 2>/dev/null
    fi
}

# ============================================
# COLOR DEFINITIONS (60/30/10 rule)
# ============================================
# 10% - Pop color for model name
POP="\033[36m"        # color 6 (cyan)

# 30% - Muted for separators, dim for reset times
MUTED="\033[38;5;8m"  # color 8 (gray)
DIM="\033[2m"         # dim attribute

# Status colors (traditional meaning)
GREEN="\033[32m"      # ≤50%
YELLOW="\033[33m"     # 51-80%
RED="\033[31m"        # >80%

RST="\033[0m"

# ============================================
# HELPER FUNCTIONS
# ============================================

# Color a percentage based on value (green/yellow/red) with warning indicator
color_pct() {
    local pct=$1
    local warn=""
    [ "$pct" -gt 80 ] && warn="${RED}⚠${RST}"
    if [ "$pct" -le 50 ]; then
        printf "${GREEN}%d%%${RST}%s" "$pct" "$warn"
    elif [ "$pct" -le 80 ]; then
        printf "${YELLOW}%d%%${RST}%s" "$pct" "$warn"
    else
        printf "${RED}%d%%${RST}%s" "$pct" "$warn"
    fi
}

# Strip ANSI escape codes from string
strip_ansi() {
    printf "%s" "$1" | sed $'s/\033\\[[0-9;]*m//g'
}

# Get visible length of string (excluding ANSI codes)
visible_len() {
    local stripped
    stripped=$(strip_ansi "$1")
    echo ${#stripped}
}

# ============================================
# TIME FORMATTING FUNCTIONS
# ============================================

# Format countdown from ISO timestamp (e.g., "4h23m" or "2d5h")
# Args: $1 = ISO timestamp, $2 = type ("5h" or "7d")
format_countdown() {
    local iso_ts=$1
    local type=$2

    if [ -z "$iso_ts" ] || [ "$iso_ts" = "null" ]; then
        echo ""
        return
    fi

    # Strip timezone suffix and milliseconds for macOS date parsing
    local ts_clean
    ts_clean=$(echo "$iso_ts" | sed 's/+00:00$//' | sed 's/Z$//' | sed 's/\.[0-9]*//')

    # Parse ISO timestamp to epoch - use TZ=UTC since API returns UTC times
    local reset_epoch
    reset_epoch=$(parse_iso_to_epoch "$ts_clean")

    if [ -z "$reset_epoch" ]; then
        echo ""
        return
    fi

    local now_epoch
    now_epoch=$(date +%s)
    local diff=$((reset_epoch - now_epoch))

    # If already past, show 0
    if [ "$diff" -le 0 ]; then
        echo "0m"
        return
    fi

    # Format based on type
    if [ "$type" = "5h" ]; then
        # Short format: hours and minutes
        local hours=$((diff / 3600))
        local mins=$(((diff % 3600) / 60))
        if [ "$hours" -gt 0 ]; then
            echo "${hours}h${mins}m"
        else
            echo "${mins}m"
        fi
    else
        # Long format: days and hours
        local days=$((diff / 86400))
        local hours=$(((diff % 86400) / 3600))
        if [ "$days" -gt 0 ]; then
            echo "${days}d${hours}h"
        else
            echo "${hours}h"
        fi
    fi
}

# Format absolute time from ISO timestamp (e.g., "6PM" or "Dec 5")
# Args: $1 = ISO timestamp, $2 = type ("5h" or "7d")
format_absolute_time() {
    local iso_ts=$1
    local type=$2

    if [ -z "$iso_ts" ] || [ "$iso_ts" = "null" ]; then
        echo ""
        return
    fi

    # Strip timezone suffix and milliseconds for macOS date parsing
    local ts_clean
    ts_clean=$(echo "$iso_ts" | sed 's/+00:00$//' | sed 's/Z$//' | sed 's/\.[0-9]*//')

    # Parse as UTC to get correct epoch, then format in local time
    local epoch
    epoch=$(parse_iso_to_epoch "$ts_clean")

    if [ -z "$epoch" ]; then
        echo ""
        return
    fi

    # Format the epoch in local time
    if [ "$type" = "5h" ]; then
        # Short-term: show time like "6pm" or "6:30pm"
        local mins
        mins=$(format_from_epoch "$epoch" "+%M")
        local result
        if [ "$mins" = "00" ]; then
            result=$(format_from_epoch "$epoch" "+%-I%p")
        else
            result=$(format_from_epoch "$epoch" "+%-I:%M%p")
        fi
        # Convert to lowercase and remove periods (AM/PM → am/pm)
        echo "$result" | tr '[:upper:]' '[:lower:]' | sed 's/\.//g'
    else
        # Long-term: show date like "Dec 5"
        format_from_epoch "$epoch" "+%b %-d"
    fi
}

# ============================================
# USAGE LIMITS FUNCTIONS
# ============================================

CACHE_FILE="/tmp/claude-usage-cache.json"
CACHE_TTL=60  # 1 minute in seconds
CREDENTIALS_FILE="$HOME/.claude/.credentials.json"

# Function to check if cache is valid
is_cache_valid() {
    if [ ! -f "$CACHE_FILE" ]; then
        return 1
    fi

    local cache_time
    cache_time=$(jq -r '.timestamp // 0' "$CACHE_FILE" 2>/dev/null)
    local current_time
    current_time=$(date +%s)
    local age=$((current_time - cache_time))

    if [ "$age" -lt "$CACHE_TTL" ]; then
        return 0
    else
        return 1
    fi
}

# Function to fetch usage from API
fetch_usage() {
    # Check if credentials file exists
    if [ ! -f "$CREDENTIALS_FILE" ]; then
        return 1
    fi

    # Extract access token
    local token
    token=$(jq -r '.claudeAiOauth.accessToken // empty' "$CREDENTIALS_FILE" 2>/dev/null)
    if [ -z "$token" ]; then
        return 1
    fi

    # Make API request with 2 second timeout
    local response
    response=$(curl -s --max-time 2 \
        -H "Authorization: Bearer $token" \
        -H "anthropic-beta: oauth-2025-04-20" \
        -H "Content-Type: application/json" \
        "https://api.anthropic.com/api/oauth/usage" 2>/dev/null)

    if ! [ -n "$response" ]; then
        return 1
    fi

    # Parse response - utilization values
    local five_hour
    five_hour=$(echo "$response" | jq -r '.five_hour.utilization // null' 2>/dev/null)
    local seven_day
    seven_day=$(echo "$response" | jq -r '.seven_day.utilization // null' 2>/dev/null)
    local seven_day_opus
    seven_day_opus=$(echo "$response" | jq -r '.seven_day_opus.utilization // null' 2>/dev/null)
    local seven_day_sonnet
    seven_day_sonnet=$(echo "$response" | jq -r '.seven_day_sonnet.utilization // null' 2>/dev/null)

    # Parse response - reset timestamps
    local five_hour_resets
    five_hour_resets=$(echo "$response" | jq -r '.five_hour.resets_at // null' 2>/dev/null)
    local seven_day_resets
    seven_day_resets=$(echo "$response" | jq -r '.seven_day.resets_at // null' 2>/dev/null)

    # At least five_hour is required
    if [ "$five_hour" = "null" ]; then
        return 1
    fi

    # Write to cache with model-specific data and reset timestamps
    local current_time
    current_time=$(date +%s)
    jq -n \
        --argjson ts "$current_time" \
        --argjson fh "$five_hour" \
        --arg fhr "$five_hour_resets" \
        --argjson sd "$seven_day" \
        --arg sdr "$seven_day_resets" \
        --argjson sdo "${seven_day_opus:-null}" \
        --argjson sds "${seven_day_sonnet:-null}" \
        '{timestamp: $ts, five_hour: $fh, five_hour_resets: $fhr, seven_day: $sd, seven_day_resets: $sdr, seven_day_opus: $sdo, seven_day_sonnet: $sds}' \
        > "$CACHE_FILE"

    # Output space-separated values (includes reset timestamps)
    echo "$five_hour $seven_day $seven_day_opus $seven_day_sonnet $five_hour_resets $seven_day_resets"
    return 0
}

# Function to get usage (from cache or API)
get_usage() {
    if is_cache_valid; then
        # Read from cache
        local five_hour
        five_hour=$(jq -r '.five_hour' "$CACHE_FILE" 2>/dev/null)
        local seven_day
        seven_day=$(jq -r '.seven_day' "$CACHE_FILE" 2>/dev/null)
        local seven_day_opus
        seven_day_opus=$(jq -r '.seven_day_opus // "null"' "$CACHE_FILE" 2>/dev/null)
        local seven_day_sonnet
        seven_day_sonnet=$(jq -r '.seven_day_sonnet // "null"' "$CACHE_FILE" 2>/dev/null)
        local five_hour_resets
        five_hour_resets=$(jq -r '.five_hour_resets // "null"' "$CACHE_FILE" 2>/dev/null)
        local seven_day_resets
        seven_day_resets=$(jq -r '.seven_day_resets // "null"' "$CACHE_FILE" 2>/dev/null)
        echo "$five_hour $seven_day $seven_day_opus $seven_day_sonnet $five_hour_resets $seven_day_resets"
    else
        # Fetch from API
        fetch_usage
    fi
}

# Function to get usage data as associative-style output
# Returns: five_hour seven_day seven_day_opus seven_day_sonnet five_hour_resets seven_day_resets
get_usage_data() {
    local usage_data
    usage_data=$(get_usage)

    if [ -z "$usage_data" ]; then
        return 1
    fi

    echo "$usage_data"
}

# ============================================
# CONTEXT USAGE FUNCTIONS
# ============================================

CONTEXT_WINDOW=200000  # Claude Sonnet 4.5 context window
AUTO_COMPACT_THRESHOLD=160000  # 80% of context window

# Function to format token count (e.g., 35234 → "35.2K")
format_token_count() {
    local tokens=$1

    if [ -z "$tokens" ] || [ "$tokens" -eq 0 ]; then
        echo "0"
        return
    fi

    # Convert to K format if >= 1000
    if [ "$tokens" -ge 1000 ]; then
        # Calculate with one decimal place
        local k_value
        k_value=$(echo "scale=1; $tokens / 1000" | bc 2>/dev/null)
        echo "${k_value}K"
    else
        echo "$tokens"
    fi
}

# Function to calculate context tokens from transcript
calculate_context_tokens() {
    local transcript_path="$1"

    # Check if transcript exists
    if [ ! -f "$transcript_path" ]; then
        return 1
    fi

    # Read last 100 lines in reverse, find first valid usage
    local context_tokens=0
    while IFS= read -r line; do
        # Skip sidechain and error messages
        if echo "$line" | grep -q '"isSidechain":true'; then
            continue
        fi
        if echo "$line" | grep -q '"isApiErrorMessage":true'; then
            continue
        fi

        # Check if line has usage object
        if echo "$line" | grep -q '"usage":{'; then
            # Extract tokens
            local input_tokens
            input_tokens=$(echo "$line" | jq -r '.message.usage.input_tokens // 0' 2>/dev/null)
            local cache_read
            cache_read=$(echo "$line" | jq -r '.message.usage.cache_read_input_tokens // 0' 2>/dev/null)
            local cache_create
            cache_create=$(echo "$line" | jq -r '.message.usage.cache_creation_input_tokens // 0' 2>/dev/null)

            # Calculate context (input side only)
            context_tokens=$((input_tokens + cache_read + cache_create))
            break  # Found most recent, stop
        fi
    done < <(tail -n 100 "$transcript_path" 2>/dev/null | tail -r 2>/dev/null || tail -n 100 "$transcript_path" 2>/dev/null | awk '{lines[NR]=$0} END {for(i=NR;i>0;i--) print lines[i]}')

    echo "$context_tokens"
}

# Function to get context data (returns "tokens_formatted percentage" e.g., "35K 18")
get_context_data() {
    # Extract transcript path from input
    local transcript_path
    transcript_path=$(echo "$input" | jq -r '.transcript_path // empty')

    if [ -z "$transcript_path" ]; then
        echo ""
        return
    fi

    # Calculate context tokens
    local context_tokens
    context_tokens=$(calculate_context_tokens "$transcript_path")

    if [ -z "$context_tokens" ] || [ "$context_tokens" -eq 0 ]; then
        echo ""
        return
    fi

    # Calculate percentage
    local percentage
    percentage=$((context_tokens * 100 / CONTEXT_WINDOW))

    # Format token count
    local formatted_tokens
    formatted_tokens=$(format_token_count "$context_tokens")

    # Return space-separated: "35K 18"
    printf "%s %d" "$formatted_tokens" "$percentage"
}

# ============================================
# BUILD THE STATUS LINE (fixed 2-row layout)
# ============================================

# Shorten model name (e.g., "claude-sonnet-4-5-20250929" → "sonnet-4-5")
short_model=$(echo "$model_name" | sed 's/^claude-//' | sed 's/-[0-9]\{8\}$//')

# Row 1: dir/branch · model (context)
row1="${dir_name}"
[ -n "$branch" ] && row1="${row1}/${branch}"
row1="${row1} ${MUTED}·${RST} ${POP}${short_model}${RST}"

ctx_data=$(get_context_data)
if [ -n "$ctx_data" ]; then
    ctx_tokens=$(echo "$ctx_data" | awk '{print $1}')
    ctx_pct=$(echo "$ctx_data" | awk '{print $2}')
    row1="${row1} (${ctx_tokens} $(color_pct $ctx_pct))"
fi

printf "%b\n" "$row1"

# Row 2: 5h | 7d · Opus | Sonnet
usage_data=$(get_usage_data)
if [ -n "$usage_data" ]; then
    read -r five_hour seven_day seven_day_opus seven_day_sonnet five_hour_resets seven_day_resets <<< "$usage_data"

    if [ -n "$five_hour" ] && [ "$five_hour" != "null" ]; then
        five_h_int=${five_hour%.*}
        five_h_countdown=$(format_countdown "$five_hour_resets" "5h")
        five_h_absolute=$(format_absolute_time "$five_hour_resets" "5h")

        row2="${RST}5h $(color_pct $five_h_int)"
        [ -n "$five_h_countdown" ] && [ -n "$five_h_absolute" ] && row2="${row2} ${MUTED}${five_h_countdown}@${five_h_absolute}${RST}"

        if [ "$seven_day" != "null" ] && [ -n "$seven_day" ]; then
            seven_d_int=${seven_day%.*}
            seven_d_countdown=$(format_countdown "$seven_day_resets" "7d")
            seven_d_absolute=$(format_absolute_time "$seven_day_resets" "7d")

            row2="${row2} ${MUTED}|${RST} ${RST}7d $(color_pct $seven_d_int)"
            [ -n "$seven_d_countdown" ] && [ -n "$seven_d_absolute" ] && row2="${row2} ${MUTED}${seven_d_countdown}@${seven_d_absolute}${RST}"

            # Add Opus | Sonnet
            opus_int=${seven_day%.*}
            if [ "$seven_day_sonnet" != "null" ] && [ -n "$seven_day_sonnet" ]; then
                sonnet_int=${seven_day_sonnet%.*}
            else
                sonnet_int=${seven_day%.*}
            fi
            row2="${row2} ${MUTED}·${RST} ${RST}Opus $(color_pct $opus_int) ${MUTED}|${RST} ${RST}Sonnet $(color_pct $sonnet_int)"
        fi

        printf "%b\n" "$row2"
    fi
fi
