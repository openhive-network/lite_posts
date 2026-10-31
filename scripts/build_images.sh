#!/bin/sh

GIT_DIR_TOP=$(git rev-parse --show-superproject-working-tree --show-toplevel | head -1)
GIT_COMMIT_SHA=$(git -C "$GIT_DIR_TOP" rev-parse HEAD || true)
if [ -z "$GIT_COMMIT_SHA" ]; then
  GIT_COMMIT_SHA="[unknown]"
fi

# CI checks out a detached HEAD: fall back to the ref CI names
GIT_CURRENT_BRANCH=$(git -C "$GIT_DIR_TOP" branch --show-current || true)
GIT_CURRENT_BRANCH=${GIT_CURRENT_BRANCH:-${CI_COMMIT_REF_NAME:-[unknown]}}

GIT_LAST_LOG_MESSAGE=$(git -C "$GIT_DIR_TOP" log --pretty=%B -1 || true)
GIT_LAST_LOG_MESSAGE=${GIT_LAST_LOG_MESSAGE:-[unknown]}

GIT_LAST_COMMITTER=$(git -C "$GIT_DIR_TOP" log --pretty="%an <%ae>" -1 || true)
GIT_LAST_COMMITTER=${GIT_LAST_COMMITTER:-[unknown]}

GIT_LAST_COMMIT_DATE=$(git -C "$GIT_DIR_TOP" log --pretty="%ad" -1 || true)
GIT_LAST_COMMIT_DATE=${GIT_LAST_COMMIT_DATE:-[unknown]}

BUILD_TIME=$(date -uIseconds)

print_help () {
cat <<-EOF
  Usage: $0 [OPTION]...

  Builds the lite-posts Docker image and the openapi-spec image (openapi/lite-api.json
  served at /openapi.json).
  OPTIONS:
    --push                 Push built image to registry
    --tag=TAG_NAME         Name of tag used for the image
    --help,-h,-?           Display this help screen and exit
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --tag=*)
        TAG="${1#*=}"
        ;;
    --push)
        PUSH=1
        ;;
    --help|-h|-\?)
        print_help
        exit 0
        ;;
    -*)
        echo "ERROR: '$1' is not a valid option"
        exit 1
        ;;
    *)
        echo "ERROR: '$1' is not a valid positional argument"
    esac
    shift
done

TAG=${TAG:-$(echo "$GIT_COMMIT_SHA" | cut -c1-8)}

if [ -z "$TAG" ]; then
  echo "No tag, please pass it at first argument" >&2
  exit 1
fi

set -eu pipefail

SCRIPTPATH="$( cd -- "$(dirname "$0")" >/dev/null 2>&1 ; pwd -P )"

export DOCKER_BUILDKIT=1

# Push under THIS project's own container registry. $CI_REGISTRY_IMAGE is the
# predefined registry path for the current project (registry.gitlab.syncad.com/efrias/
# lite_posts now, .../hive/lite-posts once moved) -- the only path the CI job token
# may push to. The '/lite-posts' leaf matches publish_images' PUBLISH_IMAGES; the spec
# image is the '/openapi-spec' leaf. Falls back to the eventual hive path for local builds.
if [ -n "${CI_REGISTRY_IMAGE:-}" ]; then
  REGISTRY="${CI_REGISTRY_IMAGE}/lite-posts"
  SPEC_REGISTRY="${CI_REGISTRY_IMAGE}/openapi-spec"
else
  REGISTRY="registry.gitlab.syncad.com/hive/lite-posts"
  SPEC_REGISTRY="registry.gitlab.syncad.com/hive/lite_posts/openapi-spec"
fi

# Try to pull latest image for cache
echo "Pulling latest image for cache..."
docker pull "${REGISTRY}:develop" 2>/dev/null || true

# Build main lite-posts image
echo "Building lite-posts..."
docker build \
  --cache-from "${REGISTRY}:develop" \
  --build-arg BUILDKIT_INLINE_CACHE=1 \
  --build-arg BUILD_TIME="$BUILD_TIME" \
  --build-arg GIT_COMMIT_SHA="$GIT_COMMIT_SHA" \
  --build-arg GIT_CURRENT_BRANCH="$GIT_CURRENT_BRANCH" \
  --build-arg GIT_LAST_LOG_MESSAGE="$GIT_LAST_LOG_MESSAGE" \
  --build-arg GIT_LAST_COMMITTER="$GIT_LAST_COMMITTER" \
  --build-arg GIT_LAST_COMMIT_DATE="$GIT_LAST_COMMIT_DATE" \
  -t "${REGISTRY}:${TAG}" \
  "${SCRIPTPATH}/.."

echo "Built lite-posts image tag ${TAG}"

# install_app.sh reports LITE_POSTS_VERSION as lite.get_info's version; an image built
# without the commit would answer "unknown", so refuse to push it
IMAGE_REVISION=$(docker image inspect --format '{{ index .Config.Labels "org.opencontainers.image.revision" }}' "${REGISTRY}:${TAG}")
IMAGE_VERSION=$(docker image inspect --format '{{ join .Config.Env "\n" }}' "${REGISTRY}:${TAG}" | sed -n 's/^LITE_POSTS_VERSION=//p')
echo "Image revision label: '${IMAGE_REVISION}', LITE_POSTS_VERSION: '${IMAGE_VERSION}'"
if [ -z "$IMAGE_REVISION" ] || [ -z "$IMAGE_VERSION" ]; then
  echo "ERROR: the image lacks its commit (org.opencontainers.image.revision / LITE_POSTS_VERSION)" >&2
  exit 1
fi

# Build the OpenAPI spec image (haf_api_node's Swagger UI reads it at /openapi.json)
echo "Building openapi-spec..."
docker build \
  --build-arg BUILD_TIME="$BUILD_TIME" \
  --build-arg GIT_COMMIT_SHA="$GIT_COMMIT_SHA" \
  -t "${SPEC_REGISTRY}:${TAG}" \
  "${SCRIPTPATH}/../openapi"

echo "Built openapi-spec image tag ${TAG}"

# push_image IMAGE: push IMAGE:TAG, plus 'latest' on the default branch and the tag name
# on protected tags
push_image () {
  docker push "$1:${TAG}"
  echo "Pushed $1:${TAG}"

  if [ "${CI_COMMIT_BRANCH:-}" = "${CI_DEFAULT_BRANCH:-develop}" ]; then
    echo "Tagging $1 with 'latest' for the default branch..."
    docker tag "$1:${TAG}" "$1:latest"
    docker push "$1:latest"
    echo "Pushed 'latest' tag"
  fi

  if [ -n "${CI_COMMIT_TAG:-}" ] && [ "${CI_COMMIT_REF_PROTECTED:-}" = "true" ]; then
    echo "Tagging $1 with version tag '${CI_COMMIT_TAG}'..."
    docker tag "$1:${TAG}" "$1:${CI_COMMIT_TAG}"
    docker push "$1:${CI_COMMIT_TAG}"
    echo "Pushed version tag '${CI_COMMIT_TAG}'"
  fi
}

if [ -n "${PUSH:-}" ]; then
  push_image "${REGISTRY}"
  push_image "${SPEC_REGISTRY}"
fi
