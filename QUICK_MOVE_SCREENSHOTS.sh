#!/bin/bash

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SCREENSHOTS_DIR="$SCRIPT_DIR/screenshots"

cd "$SCRIPT_DIR"

echo "=========================================="
echo "Quick Screenshot Mover"
echo "=========================================="
echo ""

echo "Looking for screenshots in common locations..."
echo ""

SCREENSHOT_LOCATIONS=(
    "$HOME/Downloads"
    "$HOME/Desktop"
    "$HOME/Pictures"
    "$HOME/Desktop/Screenshots"
    "$HOME/Pictures/Screenshots"
)

FOUND_FILES=()

for LOC in "${SCREENSHOT_LOCATIONS[@]}"; do
    if [ -d "$LOC" ]; then
        echo "Checking: $LOC"
        FILES=$(find "$LOC" -maxdepth 2 -type f \( -iname "*ecr*" -o -iname "*docker*" -o -iname "*alb*" -o -iname "*cloudwatch*" -o -iname "*asg*" -o -iname "*screenshot*" -o -iname "*.png" -o -iname "*.jpg" \) -mtime -1 2>/dev/null | head -10)
        if [ -n "$FILES" ]; then
            echo "  Found potential screenshots!"
            echo "$FILES" | while read -r file; do
                echo "    - $file"
                FOUND_FILES+=("$file")
            done
        fi
    fi
done

echo ""
echo "=========================================="
echo "Manual Move Instructions"
echo "=========================================="
echo ""
echo "If screenshots are in Downloads, run:"
echo "  mv ~/Downloads/*ecr*.png screenshots/ 2>/dev/null || true"
echo "  mv ~/Downloads/*docker*.png screenshots/ 2>/dev/null || true"
echo "  mv ~/Downloads/*alb*.png screenshots/ 2>/dev/null || true"
echo "  mv ~/Downloads/*cloudwatch*.png screenshots/ 2>/dev/null || true"
echo "  mv ~/Downloads/*asg*.png screenshots/ 2>/dev/null || true"
echo ""
echo "Or copy all recent PNGs from Downloads:"
echo "  cp ~/Downloads/*.png screenshots/ 2>/dev/null || true"
echo ""
echo "Then rename them:"
echo "  cd screenshots"
echo "  # Rename files manually or use mv commands"
echo ""
