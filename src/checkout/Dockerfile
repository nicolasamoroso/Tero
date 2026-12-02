# syntax=docker/dockerfile:1
FROM node:22.23.5-alpine AS build
WORKDIR /app
# Sin scripts de instalación de las dependencias (Yarn 4 los corre por defecto)
ENV YARN_ENABLE_SCRIPTS=false
COPY package.json yarn.lock .yarnrc.yml ./
COPY .yarn/releases ./.yarn/releases
RUN yarn install --immutable
COPY . .
RUN yarn build

FROM node:22.23.5-alpine AS prod-deps
WORKDIR /app
# Sin scripts de instalación de las dependencias (Yarn 4 los corre por defecto)
ENV YARN_ENABLE_SCRIPTS=false
COPY package.json yarn.lock .yarnrc.yml ./
COPY .yarn/releases ./.yarn/releases
RUN yarn workspaces focus --production

FROM node:22.23.5-alpine
ENV NODE_ENV=production
WORKDIR /app
COPY --from=prod-deps /app/node_modules ./node_modules
COPY --from=build /app/dist ./dist
COPY package.json ./
# Parches de seguridad del sistema que todavía no están en la imagen base
RUN apk upgrade --no-cache
# npm, npx, corepack y yarn no se usan en ejecución y traen vulnerabilidades propias
RUN rm -rf /usr/local/lib/node_modules /usr/local/bin/npm /usr/local/bin/npx \
    /usr/local/bin/corepack /usr/local/bin/yarn /usr/local/bin/yarnpkg /opt/yarn-*
USER node
EXPOSE 8080
CMD ["node", "dist/main.js"]
