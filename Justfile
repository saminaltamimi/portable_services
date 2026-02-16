container_runtime := env("CONTAINER_RUNTIME", `command -v podman >/dev/null 2>&1 && echo podman || echo docker`)
sudo := env("BUILD_ELEVATE", "sudo")
just_exe := just_executable()

default: list

# List all available recipes
list:
    @{{just_exe}} --list

# Generate verity signing keys (gitignored)
gen-verity-keys:
    #!/usr/bin/env bash
    set -euo pipefail
    if [ -f "_shared/verity.key" ]; then
        echo "Verity keys already exist. Remove '_shared/verity.key' to regenerate."
        exit 0
    fi
    mkdir -p _shared
    openssl req -quiet -newkey rsa:4096 -nodes \
        -keyout _shared/verity.key \
        -new -x509 -sha256 -days 3650 \
        -subj '/CN=Portable Verity Signing/' \
        -out _shared/verity.crt
    echo "Keys generated at _shared/"

# Build a portable service or sysext
build service:
    #!/usr/bin/env bash
    set -euo pipefail
    if [ ! -d "{{service}}" ]; then
        echo "ERROR: Service directory '{{service}}' not found."
        exit 1
    fi
    if [ ! -f "{{service}}/Containerfile" ]; then
        echo "ERROR: No Containerfile found in '{{service}}'."
        exit 1
    fi
    echo "==> Building {{service}}..."
    {{sudo}} rm -rf {{service}}/outdir/*
    {{container_runtime}} build -t {{service}}-build {{service}}/.
    mkdir -p {{service}}/outdir
    id=$({{container_runtime}} create {{service}}-build)
    trap "{{container_runtime}} rm -v \$id" EXIT
    if {{container_runtime}} cp $id:/portable/. {{service}}/outdir/ 2>/dev/null; then
        echo "Extracted portable service tree"
    elif {{container_runtime}} cp $id:/sysext/. {{service}}/outdir/ 2>/dev/null; then
        echo "Extracted sysext tree"
    else
        echo "ERROR: No /portable or /sysext found in {{service}}-build"
        exit 1
    fi
    echo "==> {{service}} built. Size: $(du -sh {{service}}/outdir | awk '{print $1}')"

# Sign a portable service or sysext (network disabled during key operations)
sign service:
    #!/usr/bin/env bash
    set -euo pipefail
    svc_name=$(basename "{{service}}")
    if [ ! -d "{{service}}/outdir" ] || [ -z "$(ls -A {{service}}/outdir 2>/dev/null)" ]; then
        echo "ERROR: {{service}}/outdir is empty. Run 'just build {{service}}' first."
        exit 1
    fi
    if [ ! -f "_shared/verity.key" ]; then
        echo "ERROR: Verity keys not found. Run 'just gen-verity-keys' first."
        exit 1
    fi
    echo "==> Signing ${svc_name} (network disabled during key operations)..."
    tmpdir=$(mktemp -d)
    trap "rm -rf $tmpdir" EXIT
    cp _shared/sign.Containerfile "$tmpdir/Containerfile"
    cp _shared/verity.crt "$tmpdir/"
    cp _shared/verity.key "$tmpdir/"
    {{sudo}} cp -r {{service}}/outdir "$tmpdir/outdir"
    {{sudo}} chmod -R a+rX "$tmpdir/outdir"
    {{container_runtime}} build \
        --build-arg "SERVICE_NAME=${svc_name}" \
        -t "${svc_name}-signer" \
        "$tmpdir"
    mkdir -p {{service}}/outraw
    id=$({{container_runtime}} create --entrypoint /bin/true "${svc_name}-signer")
    trap "{{container_runtime}} rm -v \$id; sudo rm -rf $tmpdir" EXIT
    {{container_runtime}} cp "$id:/${svc_name}.raw" {{service}}/outraw/
    {{container_runtime}} cp "$id:/${svc_name}.roothash" {{service}}/outraw/
    {{container_runtime}} cp "$id:/${svc_name}.roothash.p7s" {{service}}/outraw/
    echo "==> Signed artifacts saved to {{service}}/outraw/"

# Build and sign a service
package service:
    {{just_exe}} build {{service}}
    {{just_exe}} sign {{service}}

# Build all services in parallel
build-all:
    #!/usr/bin/env bash
    set -euo pipefail
    services=()
    for cf in */Containerfile; do
        svc=$(dirname "$cf")
        [ "$svc" = "_shared" ] && continue
        services+=("$svc")
    done
    if [ ${#services[@]} -eq 0 ]; then
        echo "No services found."
        exit 0
    fi
    echo "==> Building: ${services[*]}"
    pids=()
    for svc in "${services[@]}"; do
        {{just_exe}} build "$svc" &
        pids+=($!)
    done
    failed=0
    for i in "${!pids[@]}"; do
        if ! wait ${pids[$i]}; then
            echo "ERROR: ${services[$i]} build failed"
            failed=1
        fi
    done
    [ $failed -eq 0 ] || exit 1
    echo "==> All services built."

# Sign all built services
sign-all:
    #!/usr/bin/env bash
    set -euo pipefail
    signed=0
    for dir in */outdir; do
        svc=$(dirname "$dir")
        [ "$svc" = "_shared" ] && continue
        [ -z "$(ls -A "$dir" 2>/dev/null)" ] && continue
        {{just_exe}} sign "$svc"
        signed=$((signed + 1))
    done
    if [ $signed -eq 0 ]; then
        echo "No built services found to sign. Run 'just build-all' first."
        exit 1
    fi
    echo "==> All services signed."

# Build and sign everything
package-all:
    {{just_exe}} build-all
    {{just_exe}} sign-all

# Clean a specific service
clean service:
    #!/usr/bin/env bash
    set -euo pipefail
    svc_name=$(basename "{{service}}")
    {{sudo}} rm -rf {{service}}/outdir/* {{service}}/outraw/*
    {{container_runtime}} rm -f "${svc_name}-build" 2>/dev/null || true
    {{container_runtime}} rmi "${svc_name}-build" 2>/dev/null || true
    {{container_runtime}} rm -f "${svc_name}-signer" 2>/dev/null || true
    {{container_runtime}} rmi "${svc_name}-signer" 2>/dev/null || true
    echo "==> {{service}} cleaned."

# Clean everything
clean-all:
    #!/usr/bin/env bash
    set -euo pipefail
    for cf in */Containerfile; do
        svc=$(dirname "$cf")
        [ "$svc" = "_shared" ] && continue
        {{just_exe}} clean "$svc"
    done
    echo "==> All services cleaned."

# Show status of all services
status:
    #!/usr/bin/env bash
    set -euo pipefail
    printf "%-20s %-10s %-10s %-10s\n" "SERVICE" "BUILT" "SIGNED" "SIZE"
    printf "%-20s %-10s %-10s %-10s\n" "-------" "-----" "------" "----"
    for cf in */Containerfile; do
        svc=$(dirname "$cf")
        [ "$svc" = "_shared" ] && continue
        built="no"
        signed="no"
        size="-"
        if [ -d "$svc/outdir" ] && [ -n "$(ls -A "$svc/outdir" 2>/dev/null)" ]; then
            built="yes"
            size=$(du -sh "$svc/outdir" | awk '{print $1}')
        fi
        if [ -f "$svc/outraw/$svc.raw" ]; then
            signed="yes"
        fi
        printf "%-20s %-10s %-10s %-10s\n" "$svc" "$built" "$signed" "$size"
    done
