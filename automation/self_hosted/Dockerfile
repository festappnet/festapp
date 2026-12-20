FROM node:26.8.1-bookworm-slim@sha256:367679cf9792759492a486e4aa4b421764d71a9546a6dae8aab81a99eb797b3e AS build
WORKDIR /src
RUN npm install --global pnpm@11.24.0
COPY . .
WORKDIR /src/web_client
RUN pnpm install --frozen-lockfile
RUN node ../automation/configure_version.js && VITE_FESTAPP_SELF_HOSTED=true pnpm run build && \
    rm -f dist/CNAME dist/_headers dist/_redirects dist/apple-app-site-association dist/sitemap.xml dist/auth_bridge.html

FROM caddy:2.11.4@sha256:0c994536bddb66445885237f1a5dcc1916bccea922661c76b4e9fc24061f9b52 AS runtime
COPY --from=build /src/web_client/dist /srv/festapp
COPY automation/self_hosted/Caddyfile.web /etc/caddy/Caddyfile
