#!/bin/bash

set -e

cd "/Users/srikarmalothu/Downloads/Microservices Deployment"

echo "=========================================="
echo "Creating Final Submission Package"
echo "=========================================="
echo ""

echo "Step 1: Cleaning screenshots directory..."
rm -f screenshots/*.png screenshots/*.jpg 2>/dev/null || true
echo "✅ Cleaned"
echo ""

echo "Step 2: Copying your screenshots..."
cp ~/Downloads/*.png screenshots/ 2>/dev/null || cp ~/Desktop/*.png screenshots/ 2>/dev/null || true

SCREENSHOT_COUNT=$(ls -1 screenshots/*.png screenshots/*.jpg 2>/dev/null | wc -l | tr -d ' ')
echo "Found $SCREENSHOT_COUNT screenshot(s)"
if [ "$SCREENSHOT_COUNT" -gt 0 ]; then
    ls -lh screenshots/*.png screenshots/*.jpg 2>/dev/null | tail -10
fi
echo ""

echo "Step 3: Creating package..."
rm -f srikar_malothu_ass_1.zip

./package.sh > /dev/null 2>&1

if [ -f "srikar_malothu_ass_1.zip" ]; then
    ZIP_SIZE=$(ls -lh srikar_malothu_ass_1.zip | awk '{print $5}')
    echo "✅ Package created: srikar_malothu_ass_1.zip ($ZIP_SIZE)"
    echo ""
    
    echo "Step 4: Copying to Desktop..."
    cp srikar_malothu_ass_1.zip ~/Desktop/srikar_malothu_ass_1.zip
    echo "✅ Copied to Desktop!"
    echo ""
    
    echo "=========================================="
    echo "✅ FINAL PACKAGE READY!"
    echo "=========================================="
    echo ""
    echo "📦 File: ~/Desktop/srikar_malothu_ass_1.zip"
    echo "📊 Size: $ZIP_SIZE"
    echo "📸 Screenshots: $SCREENSHOT_COUNT"
    echo ""
    echo "✅ Ready to submit!"
else
    echo "❌ Failed to create package"
    exit 1
fi
