#!/bin/sh
# Native Docker client for the daemon's Linux VM. The scientific environment
# follows the engine architecture; tool image platform settings survive.
# The image supplies WINGS_DOCKER_CLI_ARCH through TARGETARCH at build time.
case "${WINGS_DOCKER_CLI_ARCH:-amd64}" in
    amd64|arm64) exec "/opt/wings-desktop/bin/docker-${WINGS_DOCKER_CLI_ARCH:-amd64}" "$@" ;;
    *) printf '%s\n' 'Unsupported WINGS_DOCKER_CLI_ARCH; expected amd64 or arm64.' >&2; exit 64 ;;
esac
