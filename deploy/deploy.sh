#!/usr/bin/env bash
# Usage: deploy.sh <image-uri>
#   e.g. deploy.sh 123456789012.dkr.ecr.ap-south-1.amazonaws.com/cicd-project:<commit-sha>
#
# Runs ON the EC2 host (as root, via SSM Run Command). It uses the instance
# role's credentials to log in to ECR, so no keys are stored anywhere.
set -euo pipefail

IMAGE_URI="${1:-}"
if [[ -z "$IMAGE_URI" ]]; then
  echo "usage: $0 <image-uri>" >&2
  exit 2
fi

CONTAINER_NAME="${CONTAINER_NAME:-cicd-project}"
HOST_PORT="${HOST_PORT:-80}"
APP_PORT="${APP_PORT:-3000}"
HEALTH_URL="${HEALTH_URL:-http://localhost:${HOST_PORT}/}"
HEALTH_RETRIES="${HEALTH_RETRIES:-10}"
HEALTH_DELAY="${HEALTH_DELAY:-3}"

# Expect <account>.dkr.ecr.<region>.amazonaws.com/<repo>:<tag> and pull the
# registry and region out of it.
uri_re='^([0-9]{12}\.dkr\.ecr\.([a-z0-9-]+)\.amazonaws\.com)/[a-z0-9._/-]+:[A-Za-z0-9._-]+$'
if [[ ! "$IMAGE_URI" =~ $uri_re ]]; then
  echo "error: '$IMAGE_URI' is not an ECR image URI" >&2
  exit 2
fi
REGISTRY="${BASH_REMATCH[1]}"
REGION="${BASH_REMATCH[2]}"

echo "==> Logging in to $REGISTRY"
aws ecr get-login-password --region "$REGION" \
  | docker login --username AWS --password-stdin "$REGISTRY"

echo "==> Pulling $IMAGE_URI"
docker pull --quiet "$IMAGE_URI"

echo "==> Replacing container '$CONTAINER_NAME'"
if docker container inspect "$CONTAINER_NAME" >/dev/null 2>&1; then
  docker stop "$CONTAINER_NAME"
  docker rm "$CONTAINER_NAME"
fi

docker run -d \
  --name "$CONTAINER_NAME" \
  --restart unless-stopped \
  -p "${HOST_PORT}:${APP_PORT}" \
  "$IMAGE_URI"

echo "==> Health check: $HEALTH_URL (up to $HEALTH_RETRIES attempts)"
for ((i = 1; i <= HEALTH_RETRIES; i++)); do
  if curl -fsS --max-time 5 -o /dev/null "$HEALTH_URL"; then
    echo "healthy on attempt $i"
    # Keep the disk from filling up: drop unused images older than 3 days.
    docker image prune -af --filter "until=72h" >/dev/null || true
    exit 0
  fi
  echo "attempt $i/$HEALTH_RETRIES failed; retrying in ${HEALTH_DELAY}s"
  sleep "$HEALTH_DELAY"
done

echo "error: health check failed after $HEALTH_RETRIES attempts" >&2
docker ps -a --filter "name=^${CONTAINER_NAME}\$" || true
echo "---- last 50 lines of container log ----" >&2
docker logs --tail 50 "$CONTAINER_NAME" 2>&1 || true
exit 1