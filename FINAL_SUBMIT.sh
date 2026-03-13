#!/bin/bash

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

echo "=========================================="
echo "Final Submission Package Creator"
echo "=========================================="
echo ""

echo "Step 1: Cleaning screenshots directory..."
rm -f screenshots/*.png screenshots/*.jpg 2>/dev/null || true
echo "✅ Cleaned"
echo ""

echo "Step 2: Copying your screenshots..."
echo "   (Make sure your screenshots are in Downloads or Desktop)"
cp ~/Downloads/*ecr*.png screenshots/ 2>/dev/null && echo "✅ Copied ECR screenshots" || true
cp ~/Downloads/*docker*.png screenshots/ 2>/dev/null && echo "✅ Copied Docker screenshots" || true
cp ~/Downloads/*alb*.png screenshots/ 2>/dev/null && echo "✅ Copied ALB screenshots" || true
cp ~/Downloads/*cloudwatch*.png screenshots/ 2>/dev/null && echo "✅ Copied CloudWatch screenshots" || true
cp ~/Downloads/*asg*.png screenshots/ 2>/dev/null && echo "✅ Copied ASG screenshots" || true

SCREENSHOT_COUNT=$(ls -1 screenshots/*.png screenshots/*.jpg 2>/dev/null | wc -l | tr -d ' ')
echo ""
echo "Found $SCREENSHOT_COUNT screenshot(s)"
ls -lh screenshots/*.png screenshots/*.jpg 2>/dev/null || echo "⚠️  No screenshots found - add them manually!"
echo ""

echo "Step 3: Creating final package..."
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
  -x "FINAL_SUBMIT.sh" \
  > /dev/null 2>&1

if [ -f "srikar_malothu_ass_1.zip" ]; then
    ZIP_SIZE=$(ls -lh srikar_malothu_ass_1.zip | awk '{print $5}')
    echo "✅ Package created: srikar_malothu_ass_1.zip ($ZIP_SIZE)"
    echo ""
    
    echo "Step 4: Copying to Desktop..."
    cp srikar_malothu_ass_1.zip ~/Desktop/srikar_malothu_ass_1.zip && \
    echo "✅ Copied to Desktop: ~/Desktop/srikar_malothu_ass_1.zip" || \
    echo "⚠️  Could not copy to Desktop - copy manually:"
    echo "   cp $(pwd)/srikar_malothu_ass_1.zip ~/Desktop/"
    echo ""
    
    echo "=========================================="
    echo "✅ FINAL PACKAGE READY!"
    echo "=========================================="
    echo ""
    echo "Location: ~/Desktop/srikar_malothu_ass_1.zip"
    echo "Size: $ZIP_SIZE"
    echo ""
    echo "Screenshots included: $SCREENSHOT_COUNT"
    echo ""
    echo "✅ Ready to submit!"
else
    echo "❌ Failed to create package"
    exit 1
fi
