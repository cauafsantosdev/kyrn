# Built by bootstrap/workload.sh, which supplies the base images from versions.env.
ARG BUILDER_IMAGE
ARG RUNTIME_IMAGE
FROM ${BUILDER_IMAGE} AS build
WORKDIR /src
ENV CGO_ENABLED=0 GOTOOLCHAIN=local GOFLAGS=-mod=readonly
COPY go.mod go.sum ./
RUN go mod download && go mod verify
COPY cmd cmd
COPY internal internal
COPY migrations migrations
ARG VERSION
ARG SOURCE
RUN go build -trimpath -ldflags "-s -w -X kyrn.local/reference/internal/runtime.Version=${VERSION} -X kyrn.local/reference/internal/runtime.Source=${SOURCE}" \
    -o /out/ ./cmd/api ./cmd/worker ./cmd/migrate

FROM ${RUNTIME_IMAGE}
ARG VERSION
ARG SOURCE
ARG INPUTS
LABEL org.opencontainers.image.title="kyrn-reference" \
      org.opencontainers.image.version="${VERSION}" \
      kyrn.local/build-id="${SOURCE}" \
      kyrn.local/source-fingerprint="${INPUTS}"
COPY --from=build /out/ /usr/local/bin/
USER 65532:65532
ENTRYPOINT ["/usr/local/bin/api"]
