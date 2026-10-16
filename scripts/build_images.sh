#!/bin/sh

GIT_COMMIT_SHA=$(git -C "$(git rev-parse --show-superproject-working-tree --show-toplevel | head -1)" rev-parse HEAD || true)
if [ -z "$GIT_COMMIT_SHA" ]; then
  GIT_COMMIT_SHA="[unknown]"
fi

print_help () {
cat <<-EOF
  Usage: $0 [OPTION]...

  Builds the lite-posts Docker image.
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
# may push to. The '/lite-posts' leaf matches publish_images' PUBLISH_IMAGES. Falls
# back to the eventual hive path for local builds.
if [ -n "${CI_REGISTRY_IMAGE:-}" ]; then
  REGISTRY="${CI_REGISTRY_IMAGE}/lite-posts"
else
  REGISTRY="registry.gitlab.syncad.com/hive/lite-posts"
fi

# Try to pull latest image for cache
echo "Pulling latest image for cache..."
docker pull "${REGISTRY}:develop" 2>/dev/null || true

# Build main lite-posts image
echo "Building lite-posts..."
docker build \
  --cache-from "${REGISTRY}:develop" \
  --build-arg BUILDKIT_INLINE_CACHE=1 \
  -t "${REGISTRY}:${TAG}" \
  "${SCRIPTPATH}/.."

echo "Built lite-posts image tag ${TAG}"

if [ -n "${PUSH:-}" ]; then
  docker push "${REGISTRY}:${TAG}"
  echo "Pushed image tag ${TAG}"

  # Add 'latest' tag on develop branch
  if [ "${CI_COMMIT_BRANCH:-}" = "${CI_DEFAULT_BRANCH:-develop}" ]; then
    echo "Tagging with 'latest' for develop branch..."
    docker tag "${REGISTRY}:${TAG}" "${REGISTRY}:latest"
    docker push "${REGISTRY}:latest"
    echo "Pushed 'latest' tag"
  fi

  # Add version tag on protected tags
  if [ -n "${CI_COMMIT_TAG:-}" ] && [ "${CI_COMMIT_REF_PROTECTED:-}" = "true" ]; then
    echo "Tagging with version tag '${CI_COMMIT_TAG}'..."
    docker tag "${REGISTRY}:${TAG}" "${REGISTRY}:${CI_COMMIT_TAG}"
    docker push "${REGISTRY}:${CI_COMMIT_TAG}"
    echo "Pushed version tag '${CI_COMMIT_TAG}'"
  fi
fi
