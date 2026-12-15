#!/usr/bin/env bash
# NetObserv Cypress runner using the prebuilt console-e2e-ci image.
# HTPasswd/user01 provisioning is intentionally excluded.
set -Eeuo pipefail



IMAGE="quay.io/rh_ee_ahonkala/console-e2e-ci"

# Host-side execution: install Podman and launch Cypress container.
if [[ "${NETOBS_IN_CI_IMAGE:-}" != "true" ]]; then

    echo "Installing Podman on Debian 12..."

    # Temporarily disable Google Chrome repository.
    for f in /etc/apt/sources.list.d/google-chrome.list \
             /etc/apt/sources.list.d/google-chrome.sources; do
        if [[ -f "$f" ]]; then
            mv "$f" "${f}.disabled"
            echo "Disabled repository: $f"
        fi
    done

    # Switch Debian HTTP repositories to HTTPS.
    for f in /etc/apt/sources.list \
             /etc/apt/sources.list.d/debian.sources; do
        if [[ -f "$f" ]]; then
            sed -i \
                -e 's|http://deb.debian.org|https://deb.debian.org|g' \
                -e 's|http://security.debian.org|https://security.debian.org|g' \
                "$f"
        fi
    done

    # Install Podman.
    apt-get update
    apt-get install -y podman

    if ! command -v podman >/dev/null 2>&1; then
        echo "ERROR: Podman installation failed."
        exit 1
    fi

    podman --version
    echo "Podman installation successful."

    WORKSPACE_HOST="$(cd "${WORKSPACE:-$PWD}" && pwd)"
    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    SCRIPT_NAME="$(basename "${BASH_SOURCE[0]}")"
    HOSTDIR_HOST="${HOSTDIR_HOST:-${WORKSPACE_HOST}/netobserv-host}"

    [[ -n "${BASTION_IP:-}" ]] || { echo "ERROR: set BASTION_IP" >&2; exit 1; }
    [[ -f "${WORKSPACE_HOST}/deploy/id_rsa" ]] || { echo "ERROR: SSH key not found under ${WORKSPACE_HOST}/deploy" >&2; exit 1; }
    mkdir -p "$HOSTDIR_HOST"

    RUN_ARGS=(run --rm --network "${PODMAN_NETWORK:-host}"
        -e NETOBS_IN_CI_IMAGE=true -e BASTION_IP -e OCP_RELEASE
        -e SUITE2RUN -e RETRYMAX -e MULTISTAGE_PARAM_OVERRIDE_CYPRESS_NOO_CS_IMAGE
        -e WORKSPACE=/workspace -v "${WORKSPACE_HOST}:/workspace"
        -v "${HOSTDIR_HOST}:/host" -v "${SCRIPT_DIR}:/script:ro" -w /workspace)

    # Mount existing kubeconfig.
    if [[ -n "${KUBECONFIG:-}" && -f "$KUBECONFIG" ]]; then
        RUN_ARGS+=(-v "${KUBECONFIG}:${KUBECONFIG}:ro" -e "KUBECONFIG=${KUBECONFIG}")
    elif [[ -f "${HOME}/.kube/config" ]]; then
        RUN_ARGS+=(-v "${HOME}/.kube:/root/.kube:ro")
    fi

    podman "${RUN_ARGS[@]}" "$IMAGE" bash "/script/${SCRIPT_NAME}"
    exit $?
fi


# All remaining steps run inside quay.io/rh_ee_ahonkala/console-e2e-ci.
HOSTDIR=/host
PLUGIN_DIR=/root/netobserv-web-console
SSH_KEY="${WORKSPACE}/deploy/id_rsa"
AUTH_DIR=/root/openstack-upi/auth
KUBECONFIG_PATH="${HOSTDIR}/kubeconfig"
SUITE2RUN="${SUITE2RUN:-Network_Observability}"
RETRYMAX="${RETRYMAX:-2}"
OCP_RELEASE="${OCP_RELEASE:-}"
MULTISTAGE_PARAM_OVERRIDE_CYPRESS_NOO_CS_IMAGE="${MULTISTAGE_PARAM_OVERRIDE_CYPRESS_NOO_CS_IMAGE:-${NOO_CATALOGSOURCE_IMAGE:-}}"

for cmd in oc jq git ssh scp npm cypress; do
    command -v "$cmd" >/dev/null 2>&1 || { echo "ERROR: $cmd is missing from $IMAGE" >&2; exit 1; }
done
[[ -n "${BASTION_IP:-}" ]] || { echo "ERROR: BASTION_IP is not set" >&2; exit 1; }
[[ -f "$SSH_KEY" ]] || { echo "ERROR: SSH key not found: $SSH_KEY" >&2; exit 1; }
mkdir -p "$HOSTDIR"

# 1. Select the plugin branch based on the OpenShift version.
PLUGIN_BRANCH=main-pf5
if [[ -n "$OCP_RELEASE" ]]; then
    OCP_MINOR="$(echo "$OCP_RELEASE" | sed -E 's/^([0-9]+\.[0-9]+).*/\1/')"
    OCP_MAJOR="${OCP_MINOR%%.*}"
    OCP_MINOR_NUM="${OCP_MINOR#*.}"
    if (( OCP_MAJOR > 4 || (OCP_MAJOR == 4 && OCP_MINOR_NUM >= 22) )); then
        PLUGIN_BRANCH=main
    elif (( OCP_MAJOR == 4 && OCP_MINOR_NUM >= 16 && OCP_MINOR_NUM <= 21 )); then
        PLUGIN_BRANCH=main-pf5
    elif [[ "$OCP_MINOR" == 4.14 ]]; then
        PLUGIN_BRANCH=main-pf4
    else
        echo "ERROR: Unsupported OCP version: $OCP_RELEASE" >&2
        exit 1
    fi
fi
echo "Using NetObserv branch: $PLUGIN_BRANCH"

# 2. Clone/update the plugin repository.
if [[ -d "$PLUGIN_DIR/.git" ]]; then
    git -C "$PLUGIN_DIR" fetch origin
    git -C "$PLUGIN_DIR" checkout "$PLUGIN_BRANCH"
    git -C "$PLUGIN_DIR" pull --ff-only origin "$PLUGIN_BRANCH"
else
    git clone --branch "$PLUGIN_BRANCH" https://github.com/netobserv/netobserv-web-console.git "$PLUGIN_DIR"
fi

# 3. Read the current API URL and fetch kubeadmin credentials from the bastion.
APIURL="$(oc whoami --show-server)"
[[ -n "$APIURL" ]] || { echo "ERROR: Cannot determine OpenShift API URL" >&2; exit 1; }
SSH_OPTS=(-i "$SSH_KEY" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null)
scp "${SSH_OPTS[@]}" "root@${BASTION_IP}:${AUTH_DIR}/kubeadmin-password" "$HOSTDIR/kubeadmin-password"
scp "${SSH_OPTS[@]}" "root@${BASTION_IP}:${AUTH_DIR}/kubeconfig" "$KUBECONFIG_PATH"
OCADMPW="$(tr -d '\r\n' < "$HOSTDIR/kubeadmin-password")"
[[ -n "$OCADMPW" && -s "$KUBECONFIG_PATH" ]] || { echo "ERROR: kubeadmin password or kubeconfig is missing" >&2; exit 1; }

# 4. Export OpenShift/Cypress settings and log in with kubeadmin.
export KUBECONFIG="$KUBECONFIG_PATH"
export CYPRESS_KUBECONFIG_PATH="$KUBECONFIG"
export OCADMPW IS_OPENSHIFT=true
export MULTISTAGE_PARAM_OVERRIDE_CYPRESS_NOO_CS_IMAGE
export CYPRESS_LOGIN_IDP=kube:admin
export CYPRESS_LOGIN_USERS="kubeadmin:${OCADMPW}"
oc login "$APIURL" -u kubeadmin -p "$OCADMPW" --insecure-skip-tls-verify=true
CONSOLE_URL="$(oc get consoles.config.openshift.io cluster -o jsonpath='{.status.appsConsoleURL}')"
[[ -n "$CONSOLE_URL" ]] || { echo "ERROR: Cannot determine console URL" >&2; exit 1; }
export CYPRESS_BASE_URL="$CONSOLE_URL"

# 5. Make cluster routes resolvable and create frontend.sh's input configuration.
OCP_ROUTES="$(oc get routes -A --no-headers | awk '{print $2}' | paste -sd ' ' -)"
[[ -z "$OCP_ROUTES" ]] || echo "$BASTION_IP $OCP_ROUTES" >> /etc/hosts
jq -n --arg apiurl "$APIURL" --arg console_url "$CONSOLE_URL" \
    --arg idp kube:admin --arg idp_user kubeadmin --arg idp_password "$OCADMPW" \
    --arg driver Cypress --arg suite "$SUITE2RUN" --arg browser electron \
    --argjson jtimeout 180000 --argjson retries "$RETRYMAX" --arg ocp_version "$OCP_RELEASE" \
    '{apiurl:$apiurl,console_url:$console_url,idp:$idp,idp_user:$idp_user,
      idp_password:$idp_password,driver:$driver,suite:$suite,browser:$browser,
      jtimeout:$jtimeout,retries:$retries,ocp_version:$ocp_version}' > "$HOSTDIR/input.json"

# 6. Install only repository-specific npm packages. The image provides Node/npm/Cypress.
cd "$PLUGIN_DIR/web"
if [[ ! -d node_modules ]]; then
    CYPRESS_INSTALL_BINARY=0 npm install
fi

# Use the Cypress executable already installed in the image.
NOW="$(date '+%Y%m%d-%H%M%S')"
LOGFILE="$HOSTDIR/${SUITE2RUN}-${NOW}.txt"
OUTDIR="$PLUGIN_DIR/web/gui_test_screenshots"
mkdir -p "$OUTDIR"

# 7. Run the integration tests and retain logs/screenshots.
set +e
NO_COLOR=1 cypress run --spec 'cypress/integration-tests/**' --config "retries=${RETRYMAX}" 2>&1 | tee "$LOGFILE"
CYPRESS_STATUS=${PIPESTATUS[0]}
set -e
[[ ! -d "$OUTDIR" ]] || cp -R "$OUTDIR" "$HOSTDIR/out-${NOW}"
echo "Cypress exit status: $CYPRESS_STATUS; log: $LOGFILE"

# Match the original frontend.sh behavior: report test failures in artifacts,
# but return success to the outer Jenkins step.
exit 0
