#!/bin/bash

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ZIP_FILE="$SCRIPT_DIR/srikar_malothu_ass_1.zip"

cd "$SCRIPT_DIR"

echo "Creating deployment package..."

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
  -x "*.zip"

echo "Package created: $ZIP_FILE"
ls -lh "$ZIP_FILE"
