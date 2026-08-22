FROM hugomods/hugo:debian-node-0.165.0 AS builder

ARG BASE_URL=https://blog.jnobrega.com

WORKDIR /src

COPY . .

RUN hugo --minify --baseURL "${BASE_URL}"

FROM nginxinc/nginx-unprivileged:alpine

COPY --from=builder /src/public /usr/share/nginx/html

EXPOSE 8080
