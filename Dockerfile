FROM --platform=${BUILDPLATFORM} node:24.22.3@sha256:49f7adaf9f1574bc45c20ea317139b39a59d7e758d0e93745e112fd85cb42623 AS build

WORKDIR /node/app


FROM build as production_buildstage

COPY package.json yarn.lock ./
COPY excalidraw-app/package.json ./excalidraw-app/
COPY packages/excalidraw/package.json ./packages/excalidraw/
COPY packages/common/package.json ./packages/common/
COPY packages/element/package.json ./packages/element/
COPY packages/math/package.json ./packages/math/
COPY packages/fractional-indexing/package.json ./packages/fractional-indexing/
COPY packages/laser-pointer/package.json ./packages/laser-pointer/
COPY packages/utils/package.json ./packages/utils/

# do not ignore optional dependencies:
# Error: Cannot find module @rollup/rollup-linux-x64-gnu
RUN --mount=type=cache,target=/root/.cache/yarn \
    npm_config_target_arch=${TARGETARCH} yarn --frozen-lockfile --network-timeout 600000

COPY . .


ARG NODE_ENV=production
ARG VITE_APP_STORAGE_PORT=5011
ARG VITE_APP_ROOM_PORT=5012

RUN npm_config_target_arch=${TARGETARCH} yarn build:app:docker

# The app is deployed as a bundle, so the image contains no package.json of its
# packages and the SBOM scanner misses them. Yarn 1 has no sbom command, so
# cyclonedx-npm reads the node_modules that yarn installed and writes the app
# and its runtime dependencies to a CycloneDX file, which the scanner reads
# from the image. npm reports a tree that yarn installed as invalid, so the
# command ignores npm errors. strip-emails.jq removes the email addresses that
# cyclonedx-npm copies from each package.json author, and fails the build if
# one remains.
# excalidraw-app imports the packages under packages/ through Vite aliases
# and does not list them as dependencies, so the command also selects every
# workspace under packages/. The examples/ workspaces are not part of the image.
ARG CYCLONEDX_NPM_VERSION=7.0.1
RUN apt-get update \
 && apt-get install -y --no-install-recommends jq \
 && rm -rf /var/lib/apt/lists/* \
 && npx --yes @cyclonedx/cyclonedx-npm@${CYCLONEDX_NPM_VERSION} \
  --omit dev --ignore-npm-errors \
  --workspace excalidraw-app \
  --workspace packages \
  --spec-version 1.6 --mc-type application \
  --output-file /tmp/excalidraw-app.cdx.json \
 && jq -f .github/scripts/sbom/strip-emails.jq /tmp/excalidraw-app.cdx.json \
  > /node/app/excalidraw-app.cdx.json

FROM --platform=${TARGETPLATFORM} nginx/nginx-unprivileged:1.30.9-alpine3.24-slim@sha256:169b069632fc542f6cee7a4bc7df2c50c27364faa26df14a0fbff44ea2092607 as production

# The base image contains zlib and busybox versions with CVE-2026-4738 and
# CVE-2026-140044. Alpine 3.24 publishes the fixed packages, so upgrade only
# those. Remove a package from the list once the base image contains its fix.
# The image runs as user 101 (nginx).
USER root
RUN apk upgrade --no-cache zlib busybox busybox-binsh ssl_client
USER 101

# nginx listens on NGINX_PORT (rendered from the template at container start).
# Defaults to 8080, the port of the unprivileged nginx image.
ENV NGINX_PORT=8080

COPY docker/default.conf.template /etc/nginx/templates/default.conf.template
COPY --from=production_buildstage /node/app/excalidraw-app/build /usr/share/nginx/html
COPY --from=production_buildstage /node/app/excalidraw-app.cdx.json /usr/share/excalidraw/

HEALTHCHECK CMD wget -q -O /dev/null http://127.0.0.1:${NGINX_PORT} || exit 1

FROM build as development

# run as the unprivileged node user, remapped to the host user (see USER_UID/USER_GID
# in .env.default), so files created in the mounted source tree belong to the host user
ARG USER_UID=1000
ARG USER_GID=1000
RUN groupmod -o -g ${USER_GID} node \
    && usermod -o -u ${USER_UID} -g ${USER_GID} node \
    && mkdir -p /node/app/node_modules \
    && chown -R node:node /node/app /home/node
USER node
