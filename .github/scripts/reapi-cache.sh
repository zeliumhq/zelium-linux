#!/bin/bash
# The remote compile cache: reapi-trust-proxy (tools/reapi-trust-proxy in zeliumhq/zelium) on the
# runner, between siso in the build container and the cache server, which it treats as untrusted
# storage. Every blob it hands siso is SHA-256 checked first, and action-cache hits come only from
# manifests that this repository's main branch attested. See README.md.
#
# Three kinds of jobs run it, and only the last one can sign anything:
#
#   The proxy job (ubuntu-latest; contents: read), .github/actions/reapi-proxy-build:
#     fetch    sparse-clones tools/reapi-trust-proxy of zelium's main branch (never a zelium-ref)
#     build    builds it; writes sha256=, commit= and path= to GITHUB_OUTPUT
#
#   A build job (contents: read, attestations: read), reapi-cache-start and reapi-cache-stop:
#     check    whether the cache can run: MODE (read|write), SLOT and the secrets
#     start    installs the proxy job's binary (PROXY_BIN, checked against PROXY_SHA256), pulls the
#              slot's manifest, loads it if gh attestation verify accepts it (signed by
#              SIGNER_WORKFLOW, build-parts.yml by default), and with WARM_KEY the manifests that
#              a cache warm-up of that Helium left in the slots under it, each that verifies
#              (signed by warm-helium-shard.yml); starts the proxy on the Docker bridge's gateway
#              and deletes the client key as soon as it serves; writes mode= and address= to
#              GITHUB_OUTPUT
#              With THINLTO_OUT (a build that links): also the slot's ThinLTO cache, SLOT.thinlto,
#              if build-parts.yml on main attested it, to THINLTO_OUT; writes thinlto=
#     stop     stops the proxy and adds its summary; fails when the cache server sent a blob whose
#              SHA-256 didn't match; writes publish=true, manifest= and sha256= when the manifest it
#              saved may be handed to a cache_part job (BUILD_OK=true, write mode, new results),
#              and the proxy's counters to STATS_OUT when that is set
#
#   A cache_part job (ubuntu-latest; id-token and attestations: write; no build code at all),
#   reapi-cache-publish:
#     inspect  checks the proxy binary and the build job's manifest (MANIFEST) against the digests
#              their jobs reported, and the manifest with reapi-trust-proxy inspect; writes
#              manifest= for actions/attest-build-provenance
#     push     publishes the attested manifest, with the client key in RUNNER_TEMP for that long
#
#   The thinlto_publish job (ubuntu-latest; id-token and attestations: write; no build code),
#   .github/actions/thinlto-publish:
#     thinlto-inspect  checks the proxy binary and the ThinLTO cache archive (THINLTO_ARCHIVE)
#                      against the digests their jobs reported, and the archive's format and slot;
#                      writes archive=
#     thinlto-push     publishes the attested archive to SLOT.thinlto if the slot still holds the
#                      archive this build restored (THINLTO_BASE, its SHA-256), or after a cold
#                      link (THINLTO_BASE=cold)
#
#   The reset job of thinlto-check.yml (ubuntu-latest; no build code, nothing to sign):
#     thinlto-reset    replaces SLOT.thinlto with the reset marker
#
#   cleanup    stops a proxy still running, deletes the client key and the rest (every job)
#
# Everything lives in $RUNNER_TEMP/zelium-reapi, outside the checkout that the build container
# mounts. siso in the container reaches the proxy over the Docker bridge (its gateway IP, a private
# address); the proxy's control endpoint stays on the runner's loopback, where the container can't
# reach it, and the client key is gone from the disk before the compile starts.
set -euo pipefail

_base_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && cd ../.. && pwd)"

# shellcheck source=scripts/retry.sh
. "${_base_dir}/scripts/retry.sh"

state="${RUNNER_TEMP:?}/zelium-reapi"
proxy="${state}/bin/reapi-trust-proxy"
output="${GITHUB_OUTPUT:-/dev/null}"
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"

# The only manifests a build trusts: attested by build-parts.yml (the reusable workflow holding the
# cache_part jobs, not build.yml that calls it) on this repository's main branch, on a
# GitHub-hosted runner. build-single.yml (self-hosted runners) never writes the cache.
trusted_repo=zeliumhq/zelium-linux
trusted_ref=refs/heads/main
signer_workflow=build-parts.yml
# The ThinLTO cache (SLOT.thinlto) is attested by build-parts.yml's thinlto_publish job alone. A
# ThinLTO cache check that found differences (thinlto-check.yml) replaces it with these bytes, which
# no one attests: builds then link cold, and only a build that did publishes a cache again.
signer_workflow_builds=build-parts.yml
thinlto_reset_marker='zelium-thinlto-reset-1'
# The biggest ThinLTO cache archive a build fetches (thinlto_cache.py's MAX_ARCHIVE): the cache
# server is untrusted, and must not fill the runner's disk with whatever it sends.
thinlto_max_size=$((8 << 30))
# The cache warm-up's shards (warm-helium-cache.yml, docs/warm-up.md) keep their manifests in slots
# of their own under the build's, SLOT.helium-<version>-<commit>.shard-<n> (<commit>: the first 12
# hex digits of the helium-linux commit the warm-up compiled), attested by the reusable workflow
# holding their publish jobs, on main as well. A shard loads its own slot's manifest with
# SIGNER_WORKFLOW=warm-helium-shard.yml; a build loads them all with WARM_KEY=<version>-<commit>
# of its own tree, so only a warm-up of exactly that Helium commit counts.
warm_signer_workflow=warm-helium-shard.yml
warm_max_shards=16

# The proxy's code comes from zelium's main branch, never from the zelium-ref a build is of.
proxy_repo=zeliumhq/zelium
proxy_branch=main
proxy_path=tools/reapi-trust-proxy
proxy_build="${RUNNER_TEMP:?}/zelium-reapi-build"

note() {
    echo "$*" >> "$summary"
}

warn() {
    echo "::warning title=Remote cache::$*"
}

# CI logs are public, and the cache server's address is a secret: GitHub masks the secret's whole
# value only, so its HOST:PORT and HOST get masks of their own before anything can print them.
mask_endpoint() {
    local hostport host

    [ -n "${ZELIUM_CACHE_ENDPOINT:-}" ] || return 0
    hostport="${ZELIUM_CACHE_ENDPOINT#*://}"
    hostport="${hostport%%/*}"
    host="${hostport%:*}"
    host="${host#[}"
    host="${host%]}"
    if [ -n "$hostport" ]; then
        echo "::add-mask::${hostport}"
    fi
    if [ -n "$host" ] && [ "$host" != "$hostport" ]; then
        echo "::add-mask::${host}"
    fi
}

# git for zeliumhq/zelium: the token goes to git through the environment only.
zgit() {
    GIT_TERMINAL_PROMPT=0 \
    GIT_CONFIG_COUNT=1 \
    GIT_CONFIG_KEY_0="url.https://x-access-token:${ZELIUM_REPO_TOKEN:?}@github.com/.insteadOf" \
    GIT_CONFIG_VALUE_0="https://github.com/" \
        git "$@"
}

sha256_of() {
    sha256sum -- "$1" | cut -d' ' -f1
}

# A private (RFC 1918) IPv4 address, the only kind the build container may reach the proxy on.
private_ipv4() {
    [[ "$1" =~ ^(10\.[0-9]{1,3}|172\.(1[6-9]|2[0-9]|3[01])|192\.168)\.[0-9]{1,3}\.[0-9]{1,3}$ ]]
}

# The gateway of Docker's default bridge (172.17.0.1 as a rule): the runner's address on the
# network the build container runs on (scripts/docker-build.sh uses --network=bridge).
bridge_ip() {
    local ips ip dev

    ips="$(docker network inspect bridge --format '{{range .IPAM.Config}}{{.Gateway}} {{end}}' \
        2>/dev/null)" || ips=''
    if [ -z "${ips// /}" ]; then
        dev="$(docker network inspect bridge \
            --format '{{index .Options "com.docker.network.bridge.name"}}' 2>/dev/null)" \
            || dev=docker0
        ips="$(ip -4 -o addr show dev "${dev:-docker0}" 2>/dev/null \
            | awk '{print $4}' | cut -d/ -f1)" || ips=''
    fi
    for ip in $ips; do
        if private_ipv4 "$ip"; then
            echo "$ip"
            return 0
        fi
    done
    return 1
}

# Writes the mTLS files and the endpoint for -upstream (umask 077, in a 0700 directory), into the
# array _upstream. Deleted again by start once the proxy serves, by cleanup, and never mounted
# into a container.
write_pki() {
    (
        umask 077
        mkdir -p "${state}/pki"
        printf '%s\n' "${ZELIUM_CACHE_CA_CERT:?}" > "${state}/pki/ca.crt"
        printf '%s\n' "${ZELIUM_CACHE_CLIENT_CERT:?}" > "${state}/pki/client.crt"
        printf '%s\n' "${ZELIUM_CACHE_CLIENT_KEY:?}" > "${state}/pki/client.key"
        printf '%s' "${ZELIUM_CACHE_ENDPOINT:?}" > "${state}/pki/endpoint"
    )
    _upstream=(-upstream "$(cat "${state}/pki/endpoint")"
               -upstream-ca "${state}/pki/ca.crt"
               -upstream-cert "${state}/pki/client.crt"
               -upstream-key "${state}/pki/client.key")
}

delete_pki() {
    rm -rf "${state}/pki"
    _upstream=()
}

# A fresh state directory with the proxy job's binary in it, checked against the digest that job
# reported (a job output, which no other job can change; an artifact of the run could be).
install_proxy() {
    local src="${PROXY_BIN:?}" want="${PROXY_SHA256:?}" have

    if ! [[ "$want" =~ ^[0-9a-f]{64}$ ]]; then
        echo "::error::PROXY_SHA256 is not a SHA-256 digest"
        return 1
    fi
    rm -rf "$state"
    mkdir -p "${state}/bin"
    chmod 700 "$state"
    install -m 0755 "$src" "$proxy"
    have="$(sha256_of "$proxy")"
    if [ "$have" != "$want" ]; then
        echo "::error title=SECURITY: reapi-trust-proxy binary mismatch::the proxy binary has" \
            "SHA-256 ${have}, but the proxy job built ${want}; it is not run"
        rm -f "$proxy"
        return 1
    fi
    "$proxy" -h > /dev/null
}

cmd_check() {
    local mode="${MODE:-off}" name missing=()

    mask_endpoint
    case "$mode" in
        read|write) ;;
        *)
            echo "remote cache: off"
            echo "enabled=false" >> "$output"
            return 0
            ;;
    esac

    for name in ZELIUM_CACHE_ENDPOINT ZELIUM_CACHE_CA_CERT ZELIUM_CACHE_CLIENT_CERT \
                ZELIUM_CACHE_CLIENT_KEY; do
        if [ -z "${!name:-}" ]; then
            missing+=("$name")
        fi
    done
    if [ ${#missing[@]} -gt 0 ]; then
        warn "building without the remote cache: ${missing[*]} not set (see README.md)"
        echo "enabled=false" >> "$output"
        return 0
    fi
    if ! [[ "$ZELIUM_CACHE_ENDPOINT" =~ ^grpcs://[^/:]+:[0-9]+$ ]]; then
        warn "building without the remote cache: ZELIUM_CACHE_ENDPOINT is not grpcs://HOST:PORT"
        echo "enabled=false" >> "$output"
        return 0
    fi
    # The proxy's own rule for slot names (manifest.go).
    if ! [[ "${SLOT:-}" =~ ^[A-Za-z0-9_.-]{1,64}$ ]]; then
        echo "::error::invalid remote cache slot '${SLOT:-}'"
        return 1
    fi

    echo "remote cache: ${mode}, slot ${SLOT}"
    echo "enabled=true" >> "$output"
}

__clone() {
    rm -rf "${proxy_build}/src"
    zgit clone --quiet --depth 1 --filter=blob:none --sparse --branch "$proxy_branch" \
            "https://github.com/${proxy_repo}.git" "${proxy_build}/src" \
        && zgit -C "${proxy_build}/src" sparse-checkout set "$proxy_path"
}

cmd_fetch() {
    local commit

    rm -rf "$proxy_build"
    mkdir -p "$proxy_build"
    RETRY_TIMES=3 retry __clone
    commit="$(git -C "${proxy_build}/src" rev-parse HEAD)"
    echo "$commit" > "${proxy_build}/commit"
    echo "reapi-trust-proxy: ${proxy_repo}@${commit} (${proxy_branch})"
}

# Static, for linux/amd64 (every runner that builds zelium; arm64 is cross-compiled), without the
# build ID and paths that would make the binary differ from one build to the next.
cmd_build() {
    local bin="${proxy_build}/out/reapi-trust-proxy" commit sum

    commit="$(cat "${proxy_build}/commit")"
    mkdir -p "${proxy_build}/out"
    (cd "${proxy_build}/src/${proxy_path}" \
        && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 RETRY_TIMES=3 \
            retry go build -trimpath -ldflags='-s -w -buildid=' -o "$bin" .)
    rm -rf "${proxy_build}/src"
    "$bin" -h > /dev/null
    sum="$(sha256_of "$bin")"
    echo "reapi-trust-proxy ${proxy_repo}@${commit}: sha256 ${sum}"
    {
        echo "sha256=${sum}"
        echo "commit=${commit}"
        echo "path=${bin}"
    } >> "$output"
}

# One try at fetching a slot's manifest (the job's own slot, or SLOT and OUT): untrusted bytes,
# checked against the server's own pointer only. A missing manifest is no error (-allow-missing).
__pull() {
    "$proxy" pull-manifest -slot "${1:-$(cat "${state}/slot")}" -out "${2:-${state}/ac.zst}" \
        -allow-missing -timeout 2m "${_upstream[@]}" 2>&1 | tee -a "${state}/pull.log"
}

# Checks a manifest's origin (FILE, signed by WORKFLOW; the slot's own manifest, signed by
# build-parts.yml or SIGNER_WORKFLOW, by default): an attestation by that workflow on main of this
# repository, made on a GitHub-hosted runner. Returns 0 when it is, 1 when GitHub says it isn't (no
# attestation of the file, HTTP 404, or none that meets the policy), and 2 when that can't be told
# (a network or API error, twice, 30 s apart).
verify_manifest() {
    local file="${1:-${state}/ac.zst}" workflow="${2:-$signer_workflow}" attempt result

    for attempt in 1 2; do
        echo "gh attestation verify $(basename "$file") --repo ${trusted_repo}" \
            "--signer-workflow ${trusted_repo}/.github/workflows/${workflow}@${trusted_ref}" \
            "--source-ref ${trusted_ref} --deny-self-hosted-runners"
        if result="$(gh attestation verify "$file" --repo "$trusted_repo" \
                --signer-workflow "${trusted_repo}/.github/workflows/${workflow}@${trusted_ref}" \
                --source-ref "$trusted_ref" --deny-self-hosted-runners 2>&1)"; then
            echo "$result"
            return 0
        fi
        echo "$result"
        # gh's words for "looked, and it isn't": no attestation of this digest at all (HTTP 404),
        # or attestations that fail the policy (signer, ref, runner).
        if grep -qiE 'HTTP 404|no attestations found|verifying with issuer|verification failed' \
                <<< "$result"; then
            return 1
        fi
        if [ "$attempt" -eq 1 ]; then
            echo "trying again in 30 s"
            sleep 30
        fi
    done
    return 2
}

# Starts the proxy with the given flags in the background and waits until its control file shows
# it is serving (it has read the mTLS files by then). Returns 1 when it exits first or takes over a
# minute. None of the job's secrets reach the process's environment.
#
# Each start logs to a serve.log of its own: the log of an earlier attempt moves to serve.N.log,
# where a process of that attempt still going keeps writing (the same file), so stop never takes
# that attempt's final counters for this one's.
__serve() {
    local pid i n=1

    rm -f "${state}/control.json"
    mkdir -p "${state}/spool"
    if [ -e "${state}/serve.log" ]; then
        while [ -e "${state}/serve.${n}.log" ]; do
            n=$((n + 1))
        done
        mv "${state}/serve.log" "${state}/serve.${n}.log"
    fi
    env -u ZELIUM_CACHE_ENDPOINT -u ZELIUM_CACHE_CA_CERT -u ZELIUM_CACHE_CLIENT_CERT \
        -u ZELIUM_CACHE_CLIENT_KEY -u GH_TOKEN -u GITHUB_TOKEN \
        nohup "$proxy" serve "$@" < /dev/null >> "${state}/serve.log" 2>&1 &
    pid=$!
    for ((i = 0; i < 120; i++)); do
        if [ -s "${state}/control.json" ]; then
            echo "$pid" > "${state}/serve.pid"
            return 0
        fi
        if ! kill -0 "$pid" 2>/dev/null; then
            echo "reapi-trust-proxy exited before it was ready:"
            tail -n 20 "${state}/serve.log"
            return 1
        fi
        sleep 0.5
    done
    echo "reapi-trust-proxy is not ready after a minute"
    # Gone before another attempt starts, so that it can't write that one's control file.
    kill "$pid" 2>/dev/null || true
    for ((i = 0; i < 20; i++)); do
        kill -0 "$pid" 2>/dev/null || return 1
        sleep 0.5
    done
    kill -9 "$pid" 2>/dev/null || true
    return 1
}

__start_failed() {
    local rc=$?

    if [ "$rc" -ne 0 ]; then
        if [ -s "${state}/serve.log" ]; then
            echo "::group::reapi-trust-proxy log"
            tail -n 100 "${state}/serve.log"
            echo "::endgroup::"
        fi
        cmd_cleanup
    fi
    exit "$rc"
}

# With WARM_KEY (<version>-<commit>, a build of that Helium): pulls the manifests that a cache
# warm-up left in the slots under this job's, SLOT.helium-WARM_KEY.shard-1 to -16, and keeps each
# that warm-helium-shard.yml on main attested, as -load-ac-slot arguments in the array _warm_args.
# Neither a missing nor an unverified one stops anything: the build just has fewer hits. Once the
# server or GitHub can't be asked, it stops looking. _warm_count and _warm_note say what it found,
# for the summary.
pull_warm_manifests() {
    local slot="$1" i wslot file rc

    _warm_args=()
    _warm_count=0
    _warm_note=''
    if [ -z "${WARM_KEY:-}" ]; then
        return 0
    fi
    if ! [[ "$WARM_KEY" =~ ^[0-9]{1,4}(\.[0-9]{1,4}){3}-[0-9a-f]{12}$ ]]; then
        warn "WARM_KEY '${WARM_KEY}' is not <Helium version>-<12 hex digits>; no warm-up manifests"
        return 0
    fi
    if ! command -v gh > /dev/null 2>&1; then
        _warm_note="not loaded: gh is not installed, so they can't be verified"
        return 0
    fi
    for ((i = 1; i <= warm_max_shards; i++)); do
        wslot="${slot}.helium-${WARM_KEY}.shard-${i}"
        file="${state}/warm-${i}.zst"
        if [ "${#wslot}" -gt 64 ]; then
            warn "the warm-up slot ${wslot} is longer than 64 characters; not looked for"
            break
        fi
        # A digest mismatch is logged as SECURITY: in pull.log, and stop fails the job for it.
        if ! RETRY_TIMES=2 retry __pull "$wslot" "$file"; then
            warn "the warm-up manifest of ${wslot} could not be fetched; not looking for more"
            rm -f "$file"
            break
        fi
        if [ ! -f "$file" ]; then
            continue
        fi
        rc=0
        verify_manifest "$file" "$warm_signer_workflow" || rc=$?
        if [ "$rc" -eq 0 ]; then
            _warm_args+=(-load-ac-slot "${wslot}=${file}")
            _warm_count=$((_warm_count + 1))
        elif [ "$rc" -eq 1 ]; then
            warn "the warm-up manifest of ${wslot} is not attested by ${warm_signer_workflow} on" \
                "main; not loaded"
            rm -f "$file"
        else
            # GitHub or Sigstore can't be asked: the rest would only wait a minute each as well.
            warn "the warm-up manifest of ${wslot} could not be checked; not loading any more"
            rm -f "$file"
            break
        fi
    done
    if [ "$_warm_count" -gt 0 ]; then
        _warm_note="${_warm_count} verified (\`${warm_signer_workflow}\` on \`${trusted_ref}\`) for Helium ${WARM_KEY}: \`${slot}.helium-${WARM_KEY}.shard-*\`"
    else
        _warm_note="none for Helium ${WARM_KEY}"
    fi
    # In the log too, where the update playbook (zelium docs/ci/helium-update.md) looks for it.
    echo "Warm-up manifests: ${_warm_note}"
}

__pull_thinlto() {
    "$proxy" pull-file -slot "$1" -out "$2" -allow-missing -max-size "$thinlto_max_size" \
        -timeout 20m "${_upstream[@]}" 2>&1 \
        | tee -a "${state}/pull.log"
}

# With THINLTO_OUT: the linker's ThinLTO cache that the last build of main published for this slot
# (README.md, "ThinLTO cache"), in SLOT.thinlto, attested by build-parts.yml on main, moved to
# THINLTO_OUT for the build action to unpack. Whatever goes wrong, the build links without it.
# _thinlto_status and _thinlto_note say what it found.
pull_thinlto() {
    local tslot="${1}.thinlto" file="${state}/thinlto.tar.zst" rc size

    _thinlto_status=''
    _thinlto_note=''
    if [ -z "${THINLTO_OUT:-}" ]; then
        return 0
    fi
    rm -f "$THINLTO_OUT"
    if ! command -v gh > /dev/null 2>&1; then
        _thinlto_status=unchecked
        _thinlto_note="not loaded: gh is not installed, so it can't be verified"
        return 0
    fi
    if ! RETRY_TIMES=2 retry __pull_thinlto "$tslot" "$file"; then
        rm -f "$file"
        _thinlto_status=unreachable
        _thinlto_note="not fetched: the cache server did not send it"
        warn "the ThinLTO cache of ${tslot} could not be fetched; linking without it"
        return 0
    fi
    if [ ! -f "$file" ]; then
        _thinlto_status=missing
        _thinlto_note="none in \`${tslot}\` yet: a cold link"
        return 0
    fi
    if [ "$(head -c 64 "$file")" = "$thinlto_reset_marker" ]; then
        rm -f "$file"
        _thinlto_status=reset
        _thinlto_note="reset by a ThinLTO cache check that found differences: a cold link"
        return 0
    fi
    rc=0
    verify_manifest "$file" "$signer_workflow_builds" || rc=$?
    case "$rc" in
        0)
            size="$(stat -c %s "$file")"
            mkdir -p "$(dirname "$THINLTO_OUT")"
            mv -f "$file" "$THINLTO_OUT"
            _thinlto_status=verified
            _thinlto_note="verified (\`${signer_workflow_builds}\` on \`${trusted_ref}\`): $((size >> 20)) MiB from \`${tslot}\`"
            ;;
        1)
            _thinlto_status=unverified
            _thinlto_note="**unverified**: not attested by \`${signer_workflow_builds}\` on \`${trusted_ref}\`; not loaded"
            warn "the ThinLTO cache of ${tslot} failed gh attestation verify; linking without it"
            ;;
        *)
            _thinlto_status=unchecked
            _thinlto_note="**unchecked**: gh attestation verify could not reach GitHub or Sigstore; not loaded"
            warn "the ThinLTO cache of ${tslot} could not be checked; linking without it"
            ;;
    esac
    rm -f "$file"
}

cmd_start() {
    local mode="${MODE:?}" slot="${SLOT:?}" commit="${PROXY_COMMIT:-unknown}" publish=true
    local base base_note address bip serve_args rc served=false loads=()

    trap __start_failed EXIT
    mask_endpoint

    # Which workflow signs this slot's manifests: build-parts.yml's cache_part jobs, or a warm-up
    # shard's publish job for its own slot.
    signer_workflow="${SIGNER_WORKFLOW:-build-parts.yml}"
    case "$signer_workflow" in
        build-parts.yml|"$warm_signer_workflow") ;;
        *)
            echo "::error::SIGNER_WORKFLOW must be build-parts.yml or ${warm_signer_workflow}"
            return 1
            ;;
    esac

    if ! [[ "$commit" =~ ^[0-9a-f]{40}$ ]]; then
        commit=unknown
    fi
    install_proxy
    if ! bip="$(bridge_ip)"; then
        echo "::error::no private IPv4 gateway on Docker's bridge network for the build container" \
            "to reach reapi-trust-proxy on"
        return 1
    fi

    write_pki
    echo "$slot" > "${state}/slot"

    if RETRY_TIMES=2 retry __pull; then
        if [ ! -f "${state}/ac.zst" ]; then
            base=missing
            base_note="none in the slot yet: cold start"
        elif ! command -v gh > /dev/null 2>&1; then
            # Neither loaded nor replaced: what can't be checked isn't thrown away either.
            base=unchecked
            publish=false
            base_note="not loaded: gh is not installed, so it can't be verified; not replaced"
            warn "the slot's manifest can't be verified without gh: not loaded, and not replaced"
        else
            rc=0
            verify_manifest || rc=$?
            case "$rc" in
                0)
                    base=verified
                    base_note="verified: attested by \`${signer_workflow}\` on \`${trusted_ref}\`, GitHub-hosted"
                    ;;
                1)
                    # Fail closed: build without it. A write build that compiles anything replaces
                    # it (stop publishes only a manifest with new results).
                    base=unverified
                    base_note="**unverified**: no attestation of \`${trusted_repo}\` by \`${signer_workflow}\` on \`${trusted_ref}\`; not loaded"
                    warn "the slot's action-cache manifest failed gh attestation verify; it is not" \
                        "loaded and the build runs without its cache hits"
                    ;;
                *)
                    # GitHub's API or Sigstore couldn't be asked: a good manifest may be there, so
                    # it is neither loaded nor replaced.
                    base=unchecked
                    publish=false
                    base_note="**unchecked**: gh attestation verify could not reach GitHub or Sigstore; not loaded, not replaced"
                    warn "the slot's manifest could not be checked (network or API error); it is" \
                        "not loaded, and not replaced"
                    ;;
            esac
        fi
    elif grep -q 'SECURITY:' "${state}/pull.log"; then
        # The manifest's blob doesn't match its digest; stop fails the job for it.
        base=corrupt
        publish=false
        base_note="**corrupt**: the server sent bytes that don't match its digest"
        echo "::error title=SECURITY: CAS SHA-256 mismatch detected::the cache server sent a" \
            "manifest whose SHA-256 doesn't match; it is not used"
    else
        # Unreachable, or refusing us: read-only, so that nothing waits on uploads, and the slot's
        # manifest, unseen, isn't replaced.
        base=unreachable
        publish=false
        mode='read'
        base_note="not fetched: the cache server can't be reached (read-only from here on)"
        warn "the cache server can't be reached; building without its cache"
    fi
    rm -f "${state}/ac.new.zst"

    _warm_args=()
    _warm_count=0
    _warm_note=''
    _thinlto_status=''
    _thinlto_note=''
    if [ "$base" != unreachable ] && [ "$base" != corrupt ]; then
        pull_warm_manifests "$slot"
        pull_thinlto "$slot"
    fi

    # REAPI on the bridge's gateway, for the container; the control endpoint (stop, stats) on the
    # runner's loopback only, which the container can't reach.
    serve_args=(-listen "${bip}:0" -allow-private-listen -control-addr 127.0.0.1:0
                -expected-slot "$slot"
                -control-file "${state}/control.json" -summary-out "${state}/summary.md"
                -mem-budget-mib 512 -spool-dir "${state}/spool" "${_upstream[@]}")
    if [ "$mode" = write ]; then
        serve_args+=(-allow-write -save-ac "${state}/ac.new.zst")
    fi
    if [ "$base" = verified ]; then
        loads=(-load-ac "${state}/ac.zst")
    fi
    # The warm-up's manifests are worth hits only: when the proxy refuses them (one older than
    # -load-ac-slot), it starts without them, and the slot's own manifest is judged as before.
    if [ "$_warm_count" -gt 0 ]; then
        if __serve "${serve_args[@]}" "${loads[@]}" "${_warm_args[@]}"; then
            served=true
        else
            warn "reapi-trust-proxy did not load the warm-up's manifests; starting without them"
            _warm_note="**not loaded**: ${_warm_count} verified, but reapi-trust-proxy refused them (see its log)"
            _warm_count=0
        fi
    fi
    if [ "$served" != true ] && [ "$base" = verified ]; then
        if __serve "${serve_args[@]}" "${loads[@]}"; then
            served=true
        else
            # Attested by main but refused by this proxy (a format it doesn't know): kept.
            base=unloadable
            publish=false
            base_note="**not loaded**: verified, but reapi-trust-proxy refused it (see its log); not replaced"
            warn "reapi-trust-proxy did not load the verified manifest; starting without it"
        fi
    fi
    if [ "$served" != true ]; then
        __serve "${serve_args[@]}"
    fi

    # The proxy holds the key in memory now: nothing of it stays on the disk for the compile.
    delete_pki
    rm -f "${state}/ac.zst" "${state}"/warm-*.zst
    if [ -e "${state}/pki" ]; then
        echo "::error::could not delete the client key"
        return 1
    fi

    # The proxy picked a free port (-listen IP:0), so that runners sharing a host don't collide;
    # the control file says which.
    address="$(grep -o '"reapi":"[^"]*"' "${state}/control.json" | cut -d'"' -f4)"
    if [[ "$address" != "${bip}:"* ]] || ! private_ipv4 "${address%:*}" \
            || ! [[ "${address##*:}" =~ ^[0-9]+$ ]]; then
        echo "::error::reapi-trust-proxy serves on '${address}', not on ${bip}:PORT"
        return 1
    fi

    echo "$mode" > "${state}/mode"
    echo "$publish" > "${state}/publish"
    echo "$base" > "${state}/base"
    {
        echo "mode=${mode}"
        echo "address=${address}"
        echo "thinlto=${_thinlto_status}"
    } >> "$output"

    note "### Remote compile cache · slot \`${slot}\`"
    note ""
    note "| | |"
    note "|---|---|"
    if [ "$mode" = write ]; then
        note "| Mode | write: verified hits; stores this build's results for a cache_part job to attest and publish |"
    else
        note "| Mode | read: verified hits only |"
    fi
    note "| reapi-trust-proxy | \`${proxy_repo}@${commit:0:12}\` (${proxy_branch}) on \`${address}\` |"
    note "| Action-cache manifest | ${base_note} |"
    if [ -n "$_warm_note" ]; then
        note "| Warm-up manifests | ${_warm_note} |"
    fi
    if [ -n "$_thinlto_note" ]; then
        note "| ThinLTO cache | ${_thinlto_note} |"
    fi
    note ""

    echo "reapi-trust-proxy serves ${mode} on ${address}; manifest: ${base};" \
        "warm-up manifests: ${_warm_count}; client key deleted"
    trap - EXIT
}

cmd_stop() {
    local stats="" saved=false mismatch logged publish=false reason pid i writes
    local sum=''

    if [ ! -x "$proxy" ] || [ ! -f "${state}/control.json" ]; then
        warn "reapi-trust-proxy was not running at the end of the build"
    elif stats="$("$proxy" stop -control-file "${state}/control.json" -timeout 5m)"; then
        saved=true
    fi
    echo "$stats"
    # The counters (stop prints "stats: {...}") as JSON for a job that reports them (a warm-up
    # shard): counts only.
    if [ -n "${STATS_OUT:-}" ]; then
        if [[ "$stats" == 'stats: {'* ]]; then
            printf '%s\n' "${stats#stats: }" > "$STATS_OUT"
        else
            echo '{}' > "$STATS_OUT"
        fi
    fi

    # stop returns once the manifest and summary are written; the process ends right after.
    pid="$(cat "${state}/serve.pid" 2>/dev/null)" || pid=''
    for ((i = 0; i < 60; i++)); do
        if [ -z "$pid" ] || ! kill -0 "$pid" 2>/dev/null; then
            break
        fi
        sleep 0.5
    done

    if [ -s "${state}/serve.log" ]; then
        echo "::group::reapi-trust-proxy log"
        tail -n 300 "${state}/serve.log"
        echo "::endgroup::"
    fi
    if [ -s "${state}/summary.md" ]; then
        cat "${state}/summary.md" >> "$summary"
    fi

    # If stop lost its reply, require the proxy's final counters: from serve.log, which only the
    # proxy started last wrote to (__serve). Never publish a manifest from the log alone.
    if [ -z "$stats" ] && [ -f "${state}/serve.log" ]; then
        saved=false
        stats="$(sed -n 's/^.*final stats: {/stats: {/p' "${state}/serve.log" | tail -n 1)"
    fi
    if ! mismatch="$(jq -er '.cas_mismatch_count | select(type == "number" and . >= 0 and . == floor)' \
            <<< "${stats#stats: }")" || ! [[ "$mismatch" =~ ^[0-9]+$ ]]; then
        echo "::error::The cache proxy did not report a valid CAS mismatch count"
        echo "publish=false" >> "$output"
        return 1
    fi
    # Every attempt's log counts here: a blob rejected by any of them fails the job.
    logged="$(cat "${state}"/serve*.log "${state}/pull.log" 2>/dev/null | grep -c 'SECURITY:' || true)"
    if [ "$logged" -gt "$mismatch" ]; then
        mismatch="$logged"
    fi
    if [ "$mismatch" -gt 0 ]; then
        echo "::error title=SECURITY: CAS SHA-256 mismatch detected::the remote cache sent" \
            "${mismatch} blob(s) whose SHA-256 didn't match their digest. They were rejected" \
            "and built locally, but the cache server is corrupt or tampered with. Nothing is" \
            "attested or published; this job fails so that someone looks at the server."
        note "> [!CAUTION]"
        note "> **SECURITY: CAS SHA-256 mismatch detected.** The job failed on purpose; nothing was attested or published."
        note ""
        echo "publish=false" >> "$output"
        return 1
    fi

    # Action results this build added. A manifest without any is the one the slot has, or an empty
    # one: never worth replacing the slot with, least of all one that failed verification.
    writes="$(grep -o '"ac_writes":[0-9]*' <<< "$stats" | cut -d: -f2)" || writes=0
    writes="${writes:-0}"

    if [ "$(cat "${state}/mode" 2>/dev/null)" != write ]; then
        reason="read-only build"
    elif [ "$(cat "${state}/publish" 2>/dev/null)" != true ]; then
        reason="the slot's manifest ($(cat "${state}/base" 2>/dev/null)) could not be fetched,"
        reason+=" checked or loaded at the start, so it isn't replaced"
    elif [ "${BUILD_OK:-false}" != true ]; then
        reason="the build failed"
    elif [ "$saved" != true ] || [ ! -s "${state}/ac.new.zst" ]; then
        reason="reapi-trust-proxy did not save its manifest"
    elif [ "$writes" -eq 0 ]; then
        reason="this build added no action results"
    else
        publish=true
        sum="$(sha256_of "${state}/ac.new.zst")"
    fi

    if [ "$publish" = true ]; then
        note "Manifest with ${writes} new action result(s) handed to this part's cache_part job, which checks, attests and publishes it."
    else
        note "Manifest not published: ${reason}."
    fi
    note ""
    {
        echo "publish=${publish}"
        echo "manifest=${state}/ac.new.zst"
        echo "sha256=${sum}"
    } >> "$output"
}

# In a cache_part job: the binary and the manifest come from artifacts of the run, so both are
# checked against the digests that their jobs reported as outputs before anything runs.
cmd_inspect() {
    local slot="${SLOT:?}" want="${MANIFEST_SHA256:?}" have

    if [ "${MODE:-}" != write ]; then
        echo "::error::the cache's mode is '${MODE:-}', not write: nothing is attested"
        return 1
    fi
    if ! [[ "$slot" =~ ^[A-Za-z0-9_.-]{1,64}$ ]]; then
        echo "::error::invalid remote cache slot '${slot}'"
        return 1
    fi
    if ! [[ "$want" =~ ^[0-9a-f]{64}$ ]]; then
        echo "::error::MANIFEST_SHA256 is not a SHA-256 digest"
        return 1
    fi
    install_proxy
    install -m 0600 "${MANIFEST:?}" "${state}/ac.new.zst"
    have="$(sha256_of "${state}/ac.new.zst")"
    if [ "$have" != "$want" ]; then
        echo "::error title=SECURITY: manifest mismatch::the manifest artifact has SHA-256" \
            "${have}, but its build job saved ${want}; it is not attested"
        return 1
    fi
    echo "$slot" > "${state}/slot"

    # Format, slot and every action result, as serve -load-ac would check them.
    if ! "$proxy" inspect -in "${state}/ac.new.zst" -expected-slot "$slot"; then
        echo "::error::reapi-trust-proxy inspect rejected the manifest; it is not attested"
        note "Manifest **rejected** by \`reapi-trust-proxy inspect\`: not attested, not published."
        return 1
    fi
    echo "manifest=${state}/ac.new.zst" >> "$output"
}

cmd_push() {
    local slot

    mask_endpoint
    slot="$(cat "${state}/slot")"
    write_pki
    if RETRY_TIMES=3 retry "$proxy" push-manifest -slot "$slot" \
            -in "${state}/ac.new.zst" -timeout 5m "${_upstream[@]}" | tee "${state}/push.log"; then
        note "Published: \`$(grep '^pushed ' "${state}/push.log" | tail -n 1)\`"
    else
        # The attested file is still good; only the next build starts from the older manifest.
        warn "could not publish the action-cache manifest; the next build starts from the one before"
        note "Publishing the manifest failed; the slot keeps the one before."
    fi
    note ""
    delete_pki
}

# In the thinlto_publish job: the archive comes from an artifact of the run, so it is checked against
# the digest its build job reported, then its format and slot (thinlto_cache.py check).
cmd_thinlto_inspect() {
    local slot="${SLOT:?}.thinlto" want="${THINLTO_SHA256:-}" have archive="${state}/thinlto.tar.zst"

    if [ "${MODE:-}" != write ]; then
        echo "::error::the cache's mode is '${MODE:-}', not write: nothing is attested"
        return 1
    fi
    if ! [[ "$slot" =~ ^[A-Za-z0-9_.-]{1,64}$ ]]; then
        echo "::error::invalid ThinLTO cache slot '${slot}'"
        return 1
    fi
    if ! [[ "$want" =~ ^[0-9a-f]{64}$ ]]; then
        echo "::error::THINLTO_SHA256 is not one SHA-256 digest"
        return 1
    fi
    if ! [[ "${THINLTO_BASE:-}" =~ ^(cold|[0-9a-f]{64})$ ]]; then
        echo "::error::THINLTO_BASE is neither 'cold' nor the SHA-256 of a restored archive"
        return 1
    fi
    install_proxy
    # Moved, not copied: it may be gigabytes, on the runner's small disk.
    mv -f "${THINLTO_ARCHIVE:?}" "$archive"
    chmod 0600 "$archive"
    have="$(sha256_of "$archive")"
    if [ "$have" != "$want" ]; then
        echo "::error title=SECURITY: ThinLTO cache mismatch::the archive artifact has SHA-256" \
            "${have}, but its build job packed ${want}; it is not attested"
        return 1
    fi
    echo "$slot" > "${state}/slot"
    if ! python3 "${_base_dir}/.github/scripts/thinlto_cache.py" check "$archive" "$slot"; then
        echo "::error::the ThinLTO cache archive is not what thinlto_cache.py packs; it is not attested"
        note "ThinLTO cache archive **rejected**: not attested, not published."
        return 1
    fi
    echo "archive=${archive}" >> "$output"
}

__stat_thinlto() {
    "$proxy" stat-file -slot "$1" -allow-missing -timeout 2m "${_upstream[@]}"
}

# Replaces SLOT.thinlto only if it still holds what this build started from (THINLTO_BASE, checked
# by thinlto-inspect): the archive it restored, by SHA-256, or anything at all after a cold link.
# A build that restored an archive which a check then reset (or which a newer build replaced)
# must not put the entries it read from it back. stat-file reads the pointer only; the server is
# untrusted, so this keeps honest builds apart and proves nothing.
cmd_thinlto_push() {
    local slot base="${THINLTO_BASE:?}" current

    mask_endpoint
    slot="$(cat "${state}/slot")"
    write_pki
    if [ "$base" != cold ]; then
        if ! current="$(RETRY_TIMES=2 retry __stat_thinlto "$slot")"; then
            warn "could not read ${slot}; not publishing this build's ThinLTO cache"
            note "Not published: \`${slot}\` could not be read to compare."
            note ""
            delete_pki
            return 0
        fi
        current="$(printf '%s\n' "$current" | sed -n 's/^present .* sha256=\([0-9a-f]\{64\}\)$/\1/p' | tail -n 1)"
        if [ "$current" != "$base" ]; then
            warn "${slot} changed since this build restored it (a check reset it, or a newer build" \
                "published); not publishing this build's ThinLTO cache"
            note "Not published: \`${slot}\` no longer holds the archive this build restored" \
                "(\`${base:0:12}\`; now \`${current:-something else}\`)."
            note ""
            delete_pki
            return 0
        fi
    fi
    if RETRY_TIMES=3 retry "$proxy" push-file -slot "$slot" -in "${state}/thinlto.tar.zst" \
            -timeout 30m "${_upstream[@]}" | tee "${state}/push.log"; then
        note "Published: \`$(grep '^pushed ' "${state}/push.log" | tail -n 1)\`"
    else
        warn "could not publish the ThinLTO cache; the next build starts from the one before"
        note "Publishing the ThinLTO cache failed; the slot keeps the one before."
    fi
    note ""
    delete_pki
}

# The reset job of thinlto-check.yml: the build's link with the ThinLTO cache gave other bytes than
# one without it, so the slot gets the reset marker (see thinlto_reset_marker).
cmd_thinlto_reset() {
    local slot="${SLOT:?}.thinlto"

    if ! [[ "$slot" =~ ^[A-Za-z0-9_.-]{1,64}$ ]]; then
        echo "::error::invalid ThinLTO cache slot '${slot}'"
        return 1
    fi
    mask_endpoint
    install_proxy
    printf '%s' "$thinlto_reset_marker" > "${state}/thinlto.reset"
    write_pki
    if ! RETRY_TIMES=3 retry "$proxy" push-file -slot "$slot" -in "${state}/thinlto.reset" \
            -timeout 5m "${_upstream[@]}"; then
        delete_pki
        echo "::error::could not reset ${slot}: the next builds may link with the cache that changed the output"
        return 1
    fi
    delete_pki
    note "\`${slot}\` reset: the next builds link cold until one publishes a new ThinLTO cache."
}

cmd_cleanup() {
    local pid i

    pid="$(cat "${state}/serve.pid" 2>/dev/null)" || pid=''
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
        kill "$pid" 2>/dev/null || true
        for ((i = 0; i < 60; i++)); do
            kill -0 "$pid" 2>/dev/null || break
            sleep 0.5
        done
        kill -9 "$pid" 2>/dev/null || true
    fi
    rm -rf "$state" "$proxy_build" "${RUNNER_TEMP}/zelium-reapi-download" \
        "${RUNNER_TEMP}/zelium-reapi-manifest" "${RUNNER_TEMP}/zelium-thinlto-archive"
}

case "${1:-}" in
    check) cmd_check ;;
    fetch) cmd_fetch ;;
    build) cmd_build ;;
    start) cmd_start ;;
    stop) cmd_stop ;;
    inspect) cmd_inspect ;;
    push) cmd_push ;;
    thinlto-inspect) cmd_thinlto_inspect ;;
    thinlto-push) cmd_thinlto_push ;;
    thinlto-reset) cmd_thinlto_reset ;;
    cleanup) cmd_cleanup ;;
    *)
        echo "usage: $0 check|fetch|build|start|stop|inspect|push|thinlto-inspect|thinlto-push|thinlto-reset|cleanup" >&2
        exit 2
        ;;
esac
