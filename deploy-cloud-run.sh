#!/usr/bin/env bash
# Run in Google Cloud Shell from the repository root. No credentials in git.
set -euo pipefail
unset CLOUDSDK_RUN_REGION
set +x
cd "$(dirname "$0")"
test -f Dockerfile
case "${1:-}" in
  ""|--status) ;;
  *) echo "Usage: bash deploy-cloud-run.sh [--status]" >&2; exit 2 ;;
esac
default_project=$(gcloud config get-value project 2>/dev/null || true)
read -rp "Google Cloud project ID [$default_project]: " project
project=${project:-$default_project}
[[ $project =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]] || exit 1
export CLOUDSDK_CORE_PROJECT="$project"
region=asia-southeast1
name=ga4-mcp
runas="$name@$project.iam.gserviceaccount.com"
secret="$name-web-secret"
if [[ ${1:-} == --status ]]; then export CLOUDSDK_CORE_DISABLE_PROMPTS=1; fi
gcloud projects describe "$project" --format='value(name,projectId)'
if [[ ${1:-} == --status ]]; then
  # Do not offer to enable APIs or change any settings in diagnostic mode.
  export CLOUDSDK_CORE_DISABLE_PROMPTS=1
  services=$(gcloud run services list --region="$region" --format='value(metadata.name)') || {
    echo "Unable to list services. Check project access and Cloud Run API availability."
    exit 1
  }
  if ! grep -Fxq "$name" <<<"$services"; then
    echo "No $name service found in $region. No changes made."
    exit 0
  fi
  gcloud run services describe "$name" --region="$region" --format=json | jq '{
    url: .status.url,
    ready: [.status.conditions[]? | select(.type=="Ready") | .status],
    config: [.spec.template.spec.containers[0].env[]? |
      select(.name=="ANALYTICS_MCP_OAUTH" or .name=="ANALYTICS_MCP_ALLOW_WRITE" or .name=="ANALYTICS_MCP_ISSUER_URL") | {name,value}]
  }'
  exit 0
fi
echo "This creates a read-only Analytics service in Singapore. Cloud charges can apply."
read -rp 'Type deploy to proceed: ' ok
[[ $ok == deploy ]] || exit 1
gcloud services enable run.googleapis.com cloudbuild.googleapis.com artifactregistry.googleapis.com iam.googleapis.com secretmanager.googleapis.com analyticsadmin.googleapis.com analyticsdata.googleapis.com
services=$(gcloud run services list --region="$region" --format='value(metadata.name)')
if grep -Fxq "$name" <<<"$services"; then
  echo "Existing service found. Stopping without replacing it."
  exit 1
fi
echo "Create a dedicated Web application OAuth client or use the one prepared for this server."
echo "https://console.cloud.google.com/auth/clients?project=$project"
echo "Configure the consent screen for analytics.readonly and add your test user if required."
echo "Leave the Google redirect URI blank until the service URL is printed."
read -rp 'Web client ID: ' client
[[ $client =~ ^[a-zA-Z0-9-]+\.apps\.googleusercontent\.com$ ]] || exit 1
if ! gcloud iam service-accounts describe "$runas" >/dev/null 2>&1; then
  gcloud iam service-accounts create "$name" --display-name='GA4 MCP runtime'
else
  read -rp "Confirm $runas is dedicated to this server by typing reuse: " reuse
  [[ $reuse == reuse ]] || exit 1
fi
if ! gcloud secrets describe "$secret" >/dev/null 2>&1; then
  read -rsp 'Web client secret (hidden): ' value
  echo
  [[ -n $value ]] || exit 1
  printf %s "$value" | gcloud secrets create "$secret" --data-file=- --replication-policy=automatic
  unset value
else
  read -rp "Type reuse if $secret belongs to this web client: " reuse
  [[ $reuse == reuse ]] || exit 1
fi
gcloud secrets add-iam-policy-binding "$secret" --member="serviceAccount:$runas" --role=roles/secretmanager.secretAccessor >/dev/null
builder="ga4-mcp-build@$project.iam.gserviceaccount.com"
if ! gcloud iam service-accounts describe "$builder" >/dev/null 2>&1; then
  gcloud iam service-accounts create ga4-mcp-build --display-name='GA4 MCP source build'
else
  read -rp "Confirm $builder is a dedicated build identity by typing reuse: " reuse
  [[ $reuse == reuse ]] || exit 1
fi
gcloud projects add-iam-policy-binding "$project" --member="serviceAccount:$builder" --role=roles/run.builder --condition=None >/dev/null
# Stage only the files needed by the upstream Dockerfile, from the verified revision.
src=$(mktemp -d)
revision=f4db7102c6c7d8e5203da2b3bb9d1f128b201279
git cat-file -e "$revision^{commit}" 2>/dev/null || git fetch --depth=1 https://github.com/googleanalytics/google-analytics-mcp.git "$revision"
git archive "$revision" Dockerfile pyproject.toml README.md LICENSE analytics_mcp | tar -x -C "$src"
gcloud run deploy "$name" --region="$region" --source="$src" --service-account="$runas" \
  --build-service-account="projects/$project/serviceAccounts/$builder" \
  --no-allow-unauthenticated --max-instances=1 --min-instances=0 \
  --set-env-vars="ANALYTICS_MCP_OAUTH=true,ANALYTICS_MCP_ALLOW_WRITE=false,GOOGLE_OAUTH_CLIENT_ID=$client,GOOGLE_CLOUD_QUOTA_PROJECT=$project" \
  --set-secrets="GOOGLE_OAUTH_CLIENT_SECRET=$secret:latest"
url=$(gcloud run services describe "$name" --region="$region" --format='value(status.url)')
[[ $url == https://*.run.app ]] || exit 1
echo "Save this authorised redirect URI on your Google web client: $url/oauth/callback"
read -rp 'Press Enter once saved. '
callback=https://chatgpt.com/connector_platform_oauth_redirect
configure() {
  gcloud run services update "$name" --region="$region" --update-env-vars="ANALYTICS_MCP_ISSUER_URL=$url,ANALYTICS_MCP_ALLOWED_REDIRECT_URIS=$callback"
}
configure
# Public discovery and sign-in are necessary. MCP requests require application OAuth.
gcloud run services update "$name" --region="$region" --no-invoker-iam-check
curl --retry 5 --retry-all-errors -fsS "$url/.well-known/oauth-authorization-server" | jq -e --arg issuer "$url" '(.issuer | rtrimstr("/")) == $issuer and (.code_challenge_methods_supported | index("S256") != null)'
status=$(curl -sS -o /dev/null -w '%{http_code}' -X POST "$url/mcp" -H 'Content-Type: application/json' -d '{}')
[[ $status == 401 ]] || { echo "Unexpected unauthenticated status $status. Check service settings before connecting."; exit 1; }
echo "OAuth discovery and unauthenticated request check passed."
echo "Create a ChatGPT app with OAuth and this MCP URL: $url/mcp"
echo "Check the exact redirect URI shown in ChatGPT. Current allowlist: $callback"
read -rp 'Paste the ChatGPT redirect URI if different, or press Enter to keep: ' other
if [[ -n $other && $other != "$callback" ]]; then
  [[ $other =~ ^https://chatgpt\.com/connector/oauth/[A-Za-z0-9_-]+$ ]] || exit 1
  callback=$other
  configure
fi
echo "Connect with your Google account in ChatGPT, then ask it to list GA4 properties."
