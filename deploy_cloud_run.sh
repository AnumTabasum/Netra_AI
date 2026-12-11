#!/usr/bin/env bash
set -euo pipefail

PROJECT_ID="${GOOGLE_CLOUD_PROJECT:-$(gcloud config get-value project 2>/dev/null || true)}"
REGION="${CLOUD_RUN_REGION:-asia-south1}"
SERVICE_NAME="${CLOUD_RUN_SERVICE:-netra-ai}"

if [ -z "$PROJECT_ID" ]; then
  echo "Error: Set GOOGLE_CLOUD_PROJECT or run 'gcloud config set project YOUR_PROJECT_ID'."
  exit 1
fi

echo "Enabling required Google Cloud APIs on $PROJECT_ID..."
gcloud services enable run.googleapis.com cloudbuild.googleapis.com secretmanager.googleapis.com --project "$PROJECT_ID"

if ! gcloud secrets describe GEMINI_API_KEY --project "$PROJECT_ID" >/dev/null 2>&1; then
  if [ -z "${GEMINI_API_KEY:-}" ]; then
    echo "Secret GEMINI_API_KEY does not exist yet. Set GEMINI_API_KEY env var or create it first:"
    echo "  printf 'YOUR_KEY' | gcloud secrets create GEMINI_API_KEY --data-file=- --project '$PROJECT_ID'"
    exit 1
  fi
  printf "%s" "$GEMINI_API_KEY" | gcloud secrets create GEMINI_API_KEY --data-file=- --project "$PROJECT_ID"
fi

echo "Deploying NetraAI to Google Cloud Run ($SERVICE_NAME in $REGION)..."
gcloud run deploy "$SERVICE_NAME" \
  --source . \
  --project "$PROJECT_ID" \
  --region "$REGION" \
  --allow-unauthenticated \
  --set-env-vars "GEMINI_MODEL=gemini-3.5-flash-lite" \
  --set-secrets "GEMINI_API_KEY=GEMINI_API_KEY:latest"
