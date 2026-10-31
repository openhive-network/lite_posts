# The lite.* API's OpenAPI document (lite-api.json) for haf_api_node's Swagger UI, served
# at /openapi.json (and /) on port 80. Built by scripts/build_images.sh next to the app
# image: <registry>/lite_posts/openapi-spec:<short sha>.
FROM nginx:1.29-alpine@sha256:5616878291a2eed594aee8db4dade5878cf7edcb475e59193904b198d9b830de

ARG BUILD_TIME
ARG GIT_COMMIT_SHA
LABEL org.opencontainers.image.created="$BUILD_TIME"
LABEL org.opencontainers.image.documentation="https://gitlab.syncad.com/hive/lite_posts"
LABEL org.opencontainers.image.source="https://gitlab.syncad.com/hive/lite_posts"
LABEL org.opencontainers.image.revision="$GIT_COMMIT_SHA"
LABEL org.opencontainers.image.licenses="MIT"
LABEL org.opencontainers.image.title="Lite API OpenAPI spec"
LABEL org.opencontainers.image.description="Serves the OpenAPI document of the lite.* JSON-RPC family at /openapi.json"

COPY nginx.conf /etc/nginx/conf.d/default.conf
COPY lite-api.json /usr/share/nginx/html/openapi.json

EXPOSE 80
HEALTHCHECK --interval=30s --timeout=5s CMD wget --spider -q http://127.0.0.1:80/openapi.json || exit 1
