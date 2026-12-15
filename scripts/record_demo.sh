#!/bin/bash
set -euo pipefail

DEST_DIR="/Users/mecazor/MyProjects/BetterFinder/dist"
DESKTOP_DIR="/Users/mecazor/Desktop"
RAW_MOV="/tmp/betterfinder_raw.mov"
FINAL_MP4="$DEST_DIR/BetterFinder_Demo.mp4"
DESKTOP_MP4="$DESKTOP_DIR/BetterFinder_Demo.mp4"

mkdir -p "$DEST_DIR"
rm -f "$RAW_MOV" "$FINAL_MP4"

echo "=== Starting Screen Recording (24 seconds) ==="
screencapture -v -V 24 -m -k -C "$RAW_MOV" &
CAPTURE_PID=$!

sleep 1.5

echo "=== Running UI Demonstration Sequence ==="
osascript << 'EOF'
tell application "BetterFinder" to activate
delay 0.8

tell application "System Events"
    tell process "BetterFinder"
        -- 1. Step through file list
        key code 126 -- Up
        delay 0.6
        key code 125 -- Down (SETUP.md)
        delay 0.8
        key code 125 -- Down (requirements.txt)
        delay 0.8

        -- 2. Trigger Quick Look Preview
        keystroke " "
        delay 2.2
        key code 53 -- Escape to dismiss Quick Look
        delay 0.8

        -- 3. Live search / filter demonstration
        set focused of text field 2 of window 1 to true
        delay 0.4
        keystroke "playwright"
        delay 1.8
        keystroke "a" using command down
        key code 51 -- Backspace
        delay 0.4
        key code 53 -- Escape focus
        delay 0.8

        -- 4. Native Tabs (New Tab, Switch, Close)
        keystroke "t" using command down
        delay 1.5
        key code 125 -- Down
        delay 0.4
        key code 125 -- Down
        delay 0.8
        key code 48 using control down -- Ctrl + Tab (Switch tab)
        delay 1.2
        key code 48 using control down -- Ctrl + Tab (Switch tab)
        delay 1.0
        keystroke "w" using command down -- Close tab
        delay 0.8

        -- 5. Saved Chats dropdown
        click menu button "Saved Chats" of window 1
        delay 1.8
        key code 53 -- Dismiss menu
        delay 1.0
    end tell
end tell
EOF

echo "=== Waiting for screen capture to finalize ==="
wait "$CAPTURE_PID" || true

echo "=== Converting to Web-Optimized MP4 ==="
/opt/homebrew/bin/ffmpeg -y -i "$RAW_MOV" \
    -c:v libx264 -preset fast -crf 22 -pix_fmt yuv420p \
    -movflags +faststart \
    "$FINAL_MP4"

cp "$FINAL_MP4" "$DESKTOP_MP4"
rm -f "$RAW_MOV"

echo "=== Demo Video Saved Successfully! ==="
echo "Project: $FINAL_MP4"
echo "Desktop: $DESKTOP_MP4"
ls -lh "$FINAL_MP4" "$DESKTOP_MP4"
