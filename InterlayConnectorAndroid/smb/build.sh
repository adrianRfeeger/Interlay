#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
target="$(cd "../../kdeconnect-android" && pwd)/build/interlaySmb"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
cp go.mod go.sum *.go finder.patch "$tmp/"
cd "$tmp"
go mod vendor
patch -s -p1 < finder.patch
go test -mod=vendor ./...
mkdir -p "$target/jni/arm64-v8a" "$target/assets/licenses"
CGO_ENABLED=0 GOOS=android GOARCH=arm64 go build -mod=vendor -trimpath -buildmode=pie -ldflags="-s -w" -o "$target/jni/arm64-v8a/libinterlay_smb.so" .
cp vendor/github.com/sonroyaalmerol/go-smb-server/LICENSE "$target/assets/licenses/go-smb-server.txt"
cp vendor/golang.org/x/crypto/LICENSE "$target/assets/licenses/go-crypto.txt"
cp -f "$(go env GOROOT)/LICENSE" "$target/assets/licenses/go.txt"
