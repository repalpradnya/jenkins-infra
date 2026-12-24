#!/usr/bin/env bash
# NetObserv backend and frontend automation.
# Backend and frontend both run on the existing Jenkins inbound-agent.
# Frontend installs its own dependencies (Node.js, Cypress, browser libraries).
# HTPasswd/user01 provisioning is intentionally excluded.

set -Eeuo pipefail

NETOBS_TEST_TYPE="${NETOBS_TEST_TYPE:-all}"

WORKSPACE="${WORKSPACE:-$(pwd)}"

# ============================================================
# Backend: Ansible playbook
# ============================================================

run_backend() {
    echo "Creating NetObserv backend variables..."

    rm -rf ~/.ansible

    cd "${WORKSPACE}/ocp4-playbooks-extras"

    cp examples/ocp_network_observability_vars.yaml noo_vars.yaml

    sed -i \
        -e "s|noo_role_enable:.*$|noo_role_enable: true|g" \
        -e "s|noo_catalogsource_image:.*$|noo_catalogsource_image: \"${NOO_CATALOGSOURCE_IMAGE}\"|g" \
        noo_vars.yaml

    cp examples/inventory noo-inventory

    sed -i "s|localhost|${BASTION_IP}|g" noo-inventory
    sed -i 's/ansible_connection=local/ansible_connection=ssh/g' noo-inventory
    sed -i "s|ssh|ssh ansible_ssh_private_key_file=${WORKSPACE}/deploy/id_rsa|g" noo-inventory

    echo "Generated inventory:"
    cat noo-inventory

    echo "Generated variables:"
    cat noo_vars.yaml

    ansible all -i noo-inventory -m setup -a 'gather_subset=!all'

    ansible-playbook \
        -i noo-inventory \
        -e @noo_vars.yaml \
        playbooks/ocp-network-observability.yml

    echo "NetObserv backend playbook completed."
}


# ============================================================
# Frontend: Cypress tests
# Runs directly on the pipeline agent (no nested container).
# install_frontend_dependencies installs what the agent image lacks.
# ============================================================

NODE_VERSION="${NODE_VERSION:-20.18.1}"

# Run a command as root: directly if already root, otherwise through sudo.
as_root() {
    if [[ "$(id -u)" == "0" ]]; then
        "$@"
    else
        sudo "$@"
    fi
}

install_frontend_dependencies() {
    echo "Installing frontend dependencies..."

    # Chrome apt repo can break 'apt-get update' (key/expiry); disable it for this run.
    for f in /etc/apt/sources.list.d/google-chrome.list \
             /etc/apt/sources.list.d/google-chrome.sources; do
        if [[ -f "$f" ]]; then
            as_root mv "$f" "${f}.disabled"
            echo "Disabled repository: $f"
        fi
    done

    # Use HTTPS for Debian repositories.
    for f in /etc/apt/sources.list \
             /etc/apt/sources.list.d/debian.sources; do
        if [[ -f "$f" ]]; then
            as_root sed -i \
                -e 's|http://deb.debian.org|https://deb.debian.org|g' \
                -e 's|http://security.debian.org|https://security.debian.org|g' \
                "$f"
        fi
    done

    # System packages: tools used by this script plus the libraries Cypress (Electron) needs.
    as_root apt-get update
    as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        ca-certificates curl git openssh-client xz-utils xauth xvfb \
        libgtk-3-0 libgbm1 libnss3 libxss1 libasound2 libxtst6 libnotify4

    # Node.js: unpack into the workspace so no root is needed and nothing leaks between jobs.
    if [[ "$(uname -m)" != "x86_64" ]]; then
        echo "ERROR: Cypress frontend tests need an x86_64 agent, found $(uname -m)"
        exit 1
    fi

    NODE_DIR="${WORKSPACE}/.tools/node-v${NODE_VERSION}-linux-x64"
    if [[ ! -x "${NODE_DIR}/bin/node" ]]; then
        mkdir -p "${WORKSPACE}/.tools"
        curl -fsSL "https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-x64.tar.xz" \
            | tar -xJ -C "${WORKSPACE}/.tools"
    fi
    export PATH="${NODE_DIR}/bin:${PATH}"

    # Keep the Cypress binary cache inside the workspace.
    export CYPRESS_CACHE_FOLDER="${WORKSPACE}/.cache/Cypress"
    mkdir -p "$CYPRESS_CACHE_FOLDER"

    for tool in git scp oc node npm; do
        command -v "$tool" >/dev/null 2>&1 || { echo "ERROR: required tool missing: $tool"; exit 1; }
    done

    echo "node $(node --version), npm $(npm --version)"
}

run_frontend() {

    # Hand files back to the workspace owner so cleanWs works if this ran as root.
    trap 'chown -R "$(stat -c %u:%g "${WORKSPACE}")" "${WORKSPACE}/netobserv-host" "${WORKSPACE}/netobserv-web-console" "${WORKSPACE}/.tools" "${WORKSPACE}/.cache" 2>/dev/null || true' EXIT

    install_frontend_dependencies

    HOSTDIR="${WORKSPACE}/netobserv-host"
    PLUGIN_DIR="${WORKSPACE}/netobserv-web-console"
    SSH_KEY="${WORKSPACE}/deploy/id_rsa"
    AUTH_DIR="/root/openstack-upi/auth"
    KUBECONFIG_PATH="${HOSTDIR}/kubeconfig"

    SUITE2RUN="${SUITE2RUN:-Network_Observability}"
    RETRYMAX="${RETRYMAX:-2}"
    OCP_RELEASE="${OCP_RELEASE:-}"

    MULTISTAGE_PARAM_OVERRIDE_CYPRESS_NOO_CS_IMAGE="${MULTISTAGE_PARAM_OVERRIDE_CYPRESS_NOO_CS_IMAGE:-${NOO_CATALOGSOURCE_IMAGE:-}}"

    mkdir -p "$HOSTDIR"

    # 1. Select plugin branch based on OpenShift version.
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
            echo "ERROR: Unsupported OCP version: $OCP_RELEASE"
            exit 1
        fi
    fi

    echo "Using NetObserv branch: $PLUGIN_BRANCH"

    # 2. Clone/update plugin repository.
    if [[ -d "$PLUGIN_DIR/.git" ]]; then
        git -C "$PLUGIN_DIR" fetch origin
        git -C "$PLUGIN_DIR" checkout "$PLUGIN_BRANCH"
        git -C "$PLUGIN_DIR" pull --ff-only origin "$PLUGIN_BRANCH"
    else
        git clone --branch "$PLUGIN_BRANCH" \
            https://github.com/netobserv/netobserv-web-console.git \
            "$PLUGIN_DIR"
    fi

    # 3. Fetch kubeadmin credentials from bastion.
    SSH_OPTS=(
        -i "$SSH_KEY"
        -o StrictHostKeyChecking=no
        -o UserKnownHostsFile=/dev/null
    )

    scp "${SSH_OPTS[@]}" \
        "root@${BASTION_IP}:${AUTH_DIR}/kubeadmin-password" \
        "$HOSTDIR/kubeadmin-password"

    scp "${SSH_OPTS[@]}" \
        "root@${BASTION_IP}:${AUTH_DIR}/kubeconfig" \
        "$KUBECONFIG_PATH"

    OCADMPW="$(tr -d '\r\n' < "$HOSTDIR/kubeadmin-password")"

    # 4. Configure OpenShift and Cypress.
    export KUBECONFIG="$KUBECONFIG_PATH"
    export CYPRESS_KUBECONFIG_PATH="$KUBECONFIG"
    export OCADMPW IS_OPENSHIFT=true
    export MULTISTAGE_PARAM_OVERRIDE_CYPRESS_NOO_CS_IMAGE
    export CYPRESS_LOGIN_IDP=kube:admin
    export CYPRESS_LOGIN_USERS="kubeadmin:${OCADMPW}"

    APIURL="$(oc whoami --show-server)"

    oc login "$APIURL" \
        -u kubeadmin \
        -p "$OCADMPW" \
        --insecure-skip-tls-verify=true

    CONSOLE_URL="$(oc get consoles.config.openshift.io cluster \
        -o jsonpath='{.status.appsConsoleURL}')"

    export CYPRESS_BASE_URL="$CONSOLE_URL"

    # 5. Make cluster routes resolvable.
    OCP_ROUTES="$(oc get routes -A --no-headers | awk '{print $3}' | paste -sd ' ' -)"

    if [[ -n "$OCP_ROUTES" ]]; then
        echo "$BASTION_IP $OCP_ROUTES" | as_root tee -a /etc/hosts >/dev/null
    fi

    # 6. Install repository-specific npm packages.
    cd "$PLUGIN_DIR/web"

    if [[ ! -d node_modules ]]; then
        npm install
    fi

    npx cypress verify

    # 7. Run Cypress tests and retain logs/screenshots.
    NOW="$(date '+%Y%m%d-%H%M%S')"
    LOGFILE="$HOSTDIR/${SUITE2RUN}-${NOW}.txt"
    OUTDIR="$PLUGIN_DIR/web/gui_test_screenshots"

    mkdir -p "$OUTDIR"

    set +e
    NO_COLOR=1 npx cypress run \
        --spec 'cypress/integration-tests/**' \
        --config "retries=${RETRYMAX}" 2>&1 | tee "$LOGFILE"

    CYPRESS_STATUS=${PIPESTATUS[0]}
    set -e

    [[ ! -d "$OUTDIR" ]] || cp -R "$OUTDIR" "$HOSTDIR/out-${NOW}"

    echo "Cypress exit status: $CYPRESS_STATUS"
    echo "Cypress log: $LOGFILE"

    # Preserve original behavior: report failures in artifacts,
    # but return success to the outer Jenkins step.
    exit 0
}


# ============================================================
# Execute requested mode
# ============================================================

case "$NETOBS_TEST_TYPE" in
    backend)
        run_backend
        ;;
    frontend)
        run_frontend
        ;;
    *)
        echo "Set NETOBS_TEST_TYPE to backend or frontend."
        exit 1
        ;;
esac
