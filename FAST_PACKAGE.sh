#!/bin/bash

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

echo "=========================================="
echo "Fast Package Creation"
echo "=========================================="
echo ""

echo "Step 1: Checking screenshots..."
SCREENSHOT_COUNT=$(ls -1 screenshots/*.png screenshots/*.jpg 2>/dev/null | wc -l | tr -d ' ')
echo "Found $SCREENSHOT_COUNT screenshot(s)"
echo ""

if [ "$SCREENSHOT_COUNT" -eq 0 ]; then
    echo "⚠️  WARNING: No screenshots found!"
    echo "   Run this first to move screenshots:"
    echo "   cp ~/Downloads/*.png screenshots/ 2>/dev/null || cp ~/Desktop/*.png screenshots/ 2>/dev/null || true"
    echo ""
    read -p "Continue anyway? (y/n) " -n 1 -r
    echo
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        exit 1
    fi
fi

echo "Step 2: Creating package..."
rm -f srikar_malothu_ass_1.zip

zip -r srikar_malothu_ass_1.zip . \
  -x "*.terraform*" \
  -x "*.tfstate*" \
  -x "terraform.tfvars" \
  -x "*.log" \
  -x ".DS_Store" \
  -x "Problem Statement.docx" \
  -x ".git/*" \
  -x "evidence/*" \
  -x "srikar_malothu_ass_1.zip" \
  -x "*.zip" \
  -x "CLEANUP_AND_PACKAGE.sh" \
  -x "QUICK_MOVE_SCREENSHOTS.sh" \
  -x "FAST_PACKAGE.sh" \
  > /dev/null 2>&1

if [ -f "srikar_malothu_ass_1.zip" ]; then
    ZIP_SIZE=$(ls -lh srikar_malothu_ass_1.zip | awk '{print $5}')
    echo "✅ Package created: srikar_malothu_ass_1.zip ($ZIP_SIZE)"
    echo ""
    echo "Location: $SCRIPT_DIR/srikar_malothu_ass_1.zip"
    echo ""
    echo "✅ Ready to submit!"
else
    echo "❌ Failed to create package"
    exit 1
fi
