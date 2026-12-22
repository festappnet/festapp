# syntax=docker/dockerfile:1
FROM --platform=$BUILDPLATFORM golang:1.27.5-alpine3.24@sha256:73ccbb50bd7aee45389a12248d61e76f144a841429551fd6208201b535b09868 AS build
ADD https://github.com/supabase/auth.git#2732acc2ae3ded09b71f5964decc631b8a2fe6bb /src
WORKDIR /src
RUN apk add --no-cache git
COPY multi-rp.patch /tmp/multi-rp.patch
RUN git apply --whitespace=error /tmp/multi-rp.patch
ARG TARGETOS
ARG TARGETARCH
RUN GOTOOLCHAIN=local CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH \
    go build -mod=readonly -trimpath -buildvcs=false \
    -ldflags '-X github.com/supabase/auth/internal/utilities.Version=v2.200.0-festapp.1' \
    -o /festapp-auth .

FROM supabase/gotrue:v2.200.0@sha256:d802683e59043f37d2e08be01cdbdc496f0003d971b0baff6963060180cc601e
COPY --from=build /festapp-auth /usr/local/bin/auth
