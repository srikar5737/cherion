#!/bin/bash

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

echo "=========================================="
echo "Cleaning Up and Creating Submission Package"
echo "=========================================="
echo ""

echo "Step 1: Removing temporary/debug scripts..."
rm -f COMPREHENSIVE_FIX.sh
rm -f START_REFRESH.sh
rm -f START_REFRESH_NOW.sh
rm -f FORCE_UPDATE.sh
rm -f APPLY_FIX.sh
rm -f ENABLE_SSM.sh
rm -f CHECK_LOGS.sh
rm -f CHECK_NEWEST_INSTANCE.sh
rm -f QUICK_SCREENSHOT_COMMANDS.sh
rm -f CLEANUP_AND_PACKAGE.sh

echo "✅ Removed temporary scripts"
echo ""

echo "Step 2: Removing unnecessary documentation files..."
rm -f STATUS_REPORT.md
rm -f DEPLOY_AND_CAPTURE.md
rm -f MANUAL_STEPS.md
rm -f AWS_CONSOLE_LINKS.md
rm -f SCREENSHOT_GUIDE.md

echo "✅ Removed temporary documentation"
echo ""

echo "Step 3: Checking screenshots directory..."
if [ ! -d "screenshots" ]; then
    mkdir -p screenshots
    echo "⚠️  Created screenshots/ directory"
    echo "   Please add your screenshots to this directory!"
else
    SCREENSHOT_COUNT=$(ls -1 screenshots/*.png screenshots/*.jpg 2>/dev/null | wc -l | tr -d ' ')
    echo "📸 Found $SCREENSHOT_COUNT screenshot(s) in screenshots/ directory"
    if [ "$SCREENSHOT_COUNT" -eq 0 ]; then
        echo "⚠️  WARNING: No screenshots found!"
        echo "   Please add screenshots before packaging"
    fi
fi
echo ""

echo "Step 4: Creating submission package..."
ZIP_FILE="srikar_malothu_ass_1.zip"

if [ -f "$ZIP_FILE" ]; then
    rm -f "$ZIP_FILE"
    echo "Removed existing zip file"
fi

zip -r "$ZIP_FILE" . \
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
  > /dev/null 2>&1

if [ -f "$ZIP_FILE" ]; then
    ZIP_SIZE=$(ls -lh "$ZIP_FILE" | awk '{print $5}')
    echo "✅ Package created: $ZIP_FILE ($ZIP_SIZE)"
    echo ""
    echo "=========================================="
    echo "Submission Package Ready!"
    echo "=========================================="
    echo ""
    echo "File: $ZIP_FILE"
    echo "Size: $ZIP_SIZE"
    echo ""
    echo "Contents:"
    unzip -l "$ZIP_FILE" | tail -20
    echo ""
    echo "✅ Ready to submit!"
else
    echo "❌ Failed to create package"
    exit 1
fi
