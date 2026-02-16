FROM docker.io/archlinux/archlinux:latest AS builder

ARG SERVICE_NAME

# Install signing tools — only step that needs network
RUN pacman -Syu --noconfirm \
      e2fsprogs erofs-utils util-linux jq \
      && pacman -Scc --noconfirm

# Everything below runs with NO network
RUN --network=none mkdir -p /build/repart.d
COPY verity.crt /build/verity.crt
COPY verity.key /build/verity.key
COPY outdir/ /portable/

# Generate ALL repart definitions dynamically — no network
RUN --network=none \
    CONTENT_SIZE=$(du -sm /portable | awk '{print $1}') && \
    ROOT_SIZE=$(( CONTENT_SIZE + CONTENT_SIZE / 2 )) && \
    VERITY_SIZE=$(( ROOT_SIZE / 128 )) && \
    if [ "$VERITY_SIZE" -lt 16 ]; then VERITY_SIZE=16; fi && \
    TOTAL_SIZE=$(( ROOT_SIZE + VERITY_SIZE + 16 )) && \
    echo "Content: ${CONTENT_SIZE}M | Root: ${ROOT_SIZE}M | Verity: ${VERITY_SIZE}M | Total: ${TOTAL_SIZE}M" && \
    printf '[Partition]\nType=root\nFormat=erofs\nCopyFiles=/portable:/\nReadOnly=yes\nVerity=data\nVerityMatchKey=root\nSizeMinBytes=%sM\nSizeMaxBytes=%sM\n' \
      "$ROOT_SIZE" "$ROOT_SIZE" > /build/repart.d/10-root.conf && \
    printf '[Partition]\nType=root-verity\nVerity=hash\nVerityMatchKey=root\nSizeMinBytes=%sM\nSizeMaxBytes=%sM\n' \
      "$VERITY_SIZE" "$VERITY_SIZE" > /build/repart.d/20-root-verity.conf && \
    printf '[Partition]\nType=root-verity-sig\nVerity=signature\nVerityMatchKey=root\n' \
      > /build/repart.d/30-root-verity-sig.conf && \
    echo "=== 10-root.conf ===" && cat /build/repart.d/10-root.conf && \
    echo "=== 20-root-verity.conf ===" && cat /build/repart.d/20-root-verity.conf && \
    echo "=== 30-root-verity-sig.conf ===" && cat /build/repart.d/30-root-verity-sig.conf && \
    echo "$TOTAL_SIZE" > /build/total_size

# Re-declare ARG after FROM — build args don't persist across stages
ARG SERVICE_NAME

# Build and sign the image — no network
RUN --network=none \
    mkdir -p /out && \
    TOTAL_SIZE=$(cat /build/total_size) && \
    systemd-repart \
      --definitions=/build/repart.d \
      --dry-run=no \
      --empty=create \
      --size=${TOTAL_SIZE}M \
      --private-key=/build/verity.key \
      --certificate=/build/verity.crt \
      --json=short \
      /out/${SERVICE_NAME}.raw > /out/repart.json \
      && cat /out/repart.json \
      && jq -r '.[] | select(.roothash != null) | .roothash' /out/repart.json | head -n1 > /out/${SERVICE_NAME}.roothash \
      && if [ ! -s /out/${SERVICE_NAME}.roothash ]; then echo "Root hash is empty!"; exit 1; fi \
      && SIG_INFO=$(jq -r '.[] | select(.file | contains("30-root-verity-sig")) | "\(.offset) \(.raw_size)"' /out/repart.json) \
      && SIG_OFFSET=$(echo $SIG_INFO | awk '{print $1}') \
      && SIG_SIZE=$(echo $SIG_INFO | awk '{print $2}') \
      && dd if=/out/${SERVICE_NAME}.raw of=/out/${SERVICE_NAME}.roothash.p7s bs=1 skip=$SIG_OFFSET count=$SIG_SIZE \
      && echo "${SERVICE_NAME}" > /out/.service_name

# Use a script to copy dynamically named files
FROM builder AS export
ARG SERVICE_NAME
RUN --network=none \
    mkdir -p /export && \
    cp /out/${SERVICE_NAME}.raw /export/ && \
    cp /out/${SERVICE_NAME}.roothash /export/ && \
    cp /out/${SERVICE_NAME}.roothash.p7s /export/

FROM scratch
COPY --from=export /export/ /
