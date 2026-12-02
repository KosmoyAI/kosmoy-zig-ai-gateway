FROM golang:1.27-alpine@sha256:f92b6ef800e499660581efdabdf25d9d817a9d124eaf900924f0504e7e27e12d AS build
WORKDIR /src
COPY mock-provider/go.mod ./
COPY mock-provider/*.go ./
# The image build is the component's check: formatting, vet and the tests run
# before the binary is produced.
RUN test -z "$(gofmt -l .)" \
    && go vet ./... \
    && go test ./... \
    && CGO_ENABLED=0 go build -trimpath -ldflags='-s -w' -o /out/mock-provider .

FROM scratch
COPY --from=build /out/mock-provider /mock-provider
COPY --from=build /usr/local/go/LICENSE /licenses/go/LICENSE
COPY LICENSE NOTICE /licenses/kosmoy/
USER 65532:65532
EXPOSE 18080
ENTRYPOINT ["/mock-provider"]
