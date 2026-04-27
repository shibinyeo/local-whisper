#!/bin/bash

################################################################################
# Voice-to-Text Script for Hyprland with whisper.cpp
# 
# Toggles audio recording on first keypress, transcribes on second keypress,
# and automatically types/copies the output into the focused window/clipboard.
#
# Features: Continuous Pipeline (Background transcribing to allow instant re-recording)
################################################################################

set -euo pipefail

# Configuration
STATE_DIR="${XDG_RUNTIME_DIR:-/tmp}/voice2text"
STATE_FILE="$STATE_DIR/state"
LOG_FILE="${XDG_RUNTIME_DIR:-/tmp}/voice2text.log"

# Path to whisper.cpp executable (adjust if installed elsewhere)
WHISPER_CPP="${WHISPER_CPP:-$HOME/.local/bin/whisper.cpp}"
WHISPER_MODEL="${WHISPER_MODEL:-$HOME/.local/share/whisper.cpp/ggml-small.en-q5_1.bin}"

# Audio recording settings
SAMPLE_RATE=16000
CHANNELS=1
AUDIO_DEVICE="${AUDIO_DEVICE:-default}"

# Text injection tool: 'wtype' (Wayland) or 'xdotool' (X11)
TEXT_INJECTOR="${TEXT_INJECTOR:-wtype}"

# Text injection method: 'copy' (clipboard only), 'paste' (clipboard + Ctrl+V), or 'type' (simulates keystrokes)
INJECTION_METHOD="${INJECTION_METHOD:-copy}"

# Startup notification (optional, requires notify-send)
USE_NOTIFICATIONS=true

################################################################################
# Utility Functions
################################################################################

log() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] $*" >> "$LOG_FILE"
}

notify() {
    if [[ "$USE_NOTIFICATIONS" == "true" ]] && command -v notify-send &> /dev/null; then
        notify-send "Voice2Text" "$1" --urgency=low --expire-time=2000
    fi
}

# Initialize state directory with proper locking
init_state() {
    mkdir -p "$STATE_DIR"
    chmod 700 "$STATE_DIR"
    
    # Ensure state file exists (atomic write)
    if [[ ! -f "$STATE_FILE" ]]; then
        echo "stopped" > "$STATE_FILE"
    fi
}

# Read current state with file locking
get_state() {
    {
        flock -s 3
        cat "$STATE_FILE"
    } 3< "$STATE_FILE"
}

# Write state with file locking
set_state() {
    local new_state="$1"
    {
        flock -x 3
        echo "$new_state" > "$STATE_FILE"
    } 3< "$STATE_FILE"
}

# Validate dependencies
check_dependencies() {
    local missing=()
    
    if [[ ! -x "$WHISPER_CPP" ]]; then
        missing+=("whisper.cpp not found at $WHISPER_CPP")
    fi
    
    if [[ ! -f "$WHISPER_MODEL" ]]; then
        missing+=("whisper.cpp model not found at $WHISPER_MODEL")
    fi
    
    if ! command -v ffmpeg &> /dev/null && ! command -v rec &> /dev/null; then
        missing+=("ffmpeg or sox (rec command) required for audio recording")
    fi
    
    if ! command -v "$TEXT_INJECTOR" &> /dev/null; then
        missing+=("$TEXT_INJECTOR not found - install it or set TEXT_INJECTOR env var")
    fi
    
    if ! command -v flock &> /dev/null; then
        missing+=("flock required for state file locking")
    fi
    
    if [[ ${#missing[@]} -gt 0 ]]; then
        echo "Error: Missing dependencies:" >&2
        printf '%s\n' "${missing[@]}" >&2
        exit 1
    fi
}

# Get the PID of the recording process if one exists
get_recording_pid() {
    if [[ -f "$STATE_DIR/recording.pid" ]]; then
        local pid
        pid=$(cat "$STATE_DIR/recording.pid" 2>/dev/null || echo "")
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            echo "$pid"
            return 0
        fi
    fi
    return 1
}

################################################################################
# Core Functions
################################################################################

start_recording() {
    # Generate a unique session ID for this specific recording
    local session_id=$(date +%s%N)
    echo "$session_id" > "$STATE_DIR/current_session"
    local audio_file="$STATE_DIR/audio_${session_id}.wav"
    
    log "Starting audio recording (Session: $session_id)"
    
    # Use ffmpeg if available (more reliable), fallback to sox
    if command -v ffmpeg &> /dev/null; then
        ffmpeg \
            -f pulse \
            -i "$AUDIO_DEVICE" \
            -acodec pcm_s16le \
            -ar "$SAMPLE_RATE" \
            -ac "$CHANNELS" \
            -t 300 \
            "$audio_file" \
            2>> "$LOG_FILE" &
    else
        # Sox recording (alternative)
        rec \
            -r "$SAMPLE_RATE" \
            -c "$CHANNELS" \
            -b 16 \
            "$audio_file" \
            2>> "$LOG_FILE" &
    fi
    
    local record_pid=$!
    echo "$record_pid" > "$STATE_DIR/recording.pid"
    
    set_state "recording"
    notify "🎤 Recording started"
    log "Recording started with PID $record_pid"
}

stop_recording() {
    log "Stopping audio recording"
    
    local pid
    if pid=$(get_recording_pid); then
        # Gracefully terminate the recording process
        kill "$pid" 2>/dev/null || true
        
        # Wait for the process to actually exit 
        local timeout=20 # 2 seconds max timeout
        while kill -0 "$pid" 2>/dev/null && [ $timeout -gt 0 ]; do
            sleep 0.1
            ((timeout--))
        done
        
        rm -f "$STATE_DIR/recording.pid"
    fi
    
    set_state "stopped"
    notify "⏹️ Recording stopped, transcribing..."
    log "Recording stopped"
}

transcribe_file() {
    local audio_file="$1"
    local transcript_file="$2"
    
    if [[ ! -f "$audio_file" ]]; then
        log "Error: Audio file not found at $audio_file"
        notify "❌ Error: No audio recorded"
        return 1
    fi
    
    log "Starting transcription of $audio_file"
    
    # Run whisper.cpp with the specified model
    local output
    if output=$("$WHISPER_CPP" \
        --model "$WHISPER_MODEL" \
        --language en \
        --output-txt \
        --output-file "${transcript_file%.txt}" \
        "$audio_file" \
        2>> "$LOG_FILE"); then
        
        if [[ -f "$transcript_file" ]]; then
            local transcript
            transcript=$(cat "$transcript_file")
            log "Transcription successful: $transcript"
            echo "$transcript"
            return 0
        else
            log "Error: Transcription output file not created"
            notify "❌ Error: Transcription failed"
            return 1
        fi
    else
        log "Error: whisper.cpp execution failed with output: $output"
        notify "❌ Error: Transcription failed"
        return 1
    fi
}

inject_text() {
    local text="$1"
    
    # Replace newlines with spaces, compress multiple spaces, and remove leading/trailing whitespace
    text=$(echo "$text" | tr '\n' ' ' | tr -s ' ' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    
    if [[ -z "$text" ]]; then
        log "No text to inject"
        return 1
    fi
    
    log "Injecting text: $text"
    
    # Use the configured text injector
    if [[ "$INJECTION_METHOD" == "copy" ]]; then
        if command -v wl-copy >/dev/null; then
            echo -n "$text" | wl-copy
            notify "📋 Copied to clipboard"
            log "Text copied to wl-clipboard"
        elif command -v xclip >/dev/null; then
            echo -n "$text" | xclip -selection clipboard
            notify "📋 Copied to clipboard"
            log "Text copied to xclip"
        else
            log "Error: wl-copy not found (install wl-clipboard)"
            notify "❌ Error: Clipboard missing"
            return 1
        fi
    elif [[ "$INJECTION_METHOD" == "paste" ]]; then
        case "$TEXT_INJECTOR" in
            wtype)
                # Wayland Paste
                if command -v wl-copy >/dev/null; then
                    echo -n "$text" | wl-copy
                    sleep 0.1 # Give clipboard manager a tiny fraction of a second to register
                    # Simulate Ctrl+V to paste
                    wtype -M ctrl v -m ctrl
                else
                    log "Warning: wl-copy not found, falling back to slow typing"
                    echo "$text" | wtype -
                fi
                ;;
            xdotool)
                # X11 Paste
                if command -v xclip >/dev/null; then
                    echo -n "$text" | xclip -selection clipboard
                    sleep 0.1
                    xdotool key ctrl+v
                else
                    log "Warning: xclip not found, falling back to slow typing"
                    xdotool type --clearmodifiers -- "$text"
                fi
                ;;
            *)
                log "Error: Unknown TEXT_INJECTOR: $TEXT_INJECTOR"
                return 1
                ;;
        esac
    else
        # Fallback type mode
        case "$TEXT_INJECTOR" in
            wtype)
                echo "$text" | wtype -
                ;;
            xdotool)
                xdotool type --clearmodifiers -- "$text"
                ;;
            *)
                log "Error: Unknown TEXT_INJECTOR: $TEXT_INJECTOR"
                return 1
                ;;
        esac
    fi
    
    if [[ "$INJECTION_METHOD" != "copy" ]]; then
        notify "✅ Text injected"
    fi
    log "Text injection complete"
}

################################################################################
# Main Toggle Logic
################################################################################

main() {
    init_state
    check_dependencies
    
    local current_state
    current_state=$(get_state)
    
    case "$current_state" in
        stopped)
            # First press: start recording
            start_recording
            ;;
        recording)
            # Second press: stop recording and prep for transcription
            stop_recording
            
            # Fetch the session ID of the recording we just stopped
            local session_id
            session_id=$(cat "$STATE_DIR/current_session" 2>/dev/null || echo "default")
            
            # ---------------------------------------------------------
            # BACKGROUND PIPELINE
            # We spawn a subshell and push it to the background so the 
            # script can exit immediately, allowing new recordings to start.
            # ---------------------------------------------------------
            (
                local audio_file="$STATE_DIR/audio_${session_id}.wav"
                local transcript_file="$STATE_DIR/transcript_${session_id}.txt"
                
                # Transcribe and inject
                if transcript=$(transcribe_file "$audio_file" "$transcript_file"); then
                    inject_text "$transcript"
                fi
                
                # Cleanup only this specific session's files
                rm -f "$audio_file" "$transcript_file"
            ) & disown
            ;;
        *)
            log "Error: Unknown state: $current_state"
            set_state "stopped"
            exit 1
            ;;
    esac
}

# Run main function
main "$@"
