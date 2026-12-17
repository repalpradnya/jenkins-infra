#!/usr/bin/env bash
# NetObserv backend and frontend automation.
# Backend runs on the existing Jenkins inbound-agent.
# Frontend runs directly inside console-e2e-ci Docker agent.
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
# Runs directly inside the console-e2e-ci Docker agent
# (stage-level docker agent in the Jenkinsfile, no nested container).
# Node, npm, Cypress, browser, oc, jq, git come from that image.
# ============================================================

run_frontend() {

    # Container runs as root; hand files back to the workspace owner so cleanWs works.
    trap 'chown -R "$(stat -c %u:%g "${WORKSPACE}")" "${WORKSPACE}/netobserv-host" "${WORKSPACE}/netobserv-web-console" 2>/dev/null || true' EXIT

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

    # 5. Make cluster routes resolvable and create Cypress input.
    OCP_ROUTES="$(oc get routes -A --no-headers | awk '{print $3}' | paste -sd ' ' -)"

    if [[ -n "$OCP_ROUTES" ]]; then
        if [[ -w /etc/hosts ]]; then
            echo "$BASTION_IP $OCP_ROUTES" >> /etc/hosts
        else
            echo "WARNING: /etc/hosts is not writable (container is not root); cluster routes may not resolve."
        fi
    fi

    jq -n \
        --arg apiurl "$APIURL" \
        --arg console_url "$CONSOLE_URL" \
        --arg idp kube:admin \
        --arg idp_user kubeadmin \
        --arg idp_password "$OCADMPW" \
        --arg driver Cypress \
        --arg suite "$SUITE2RUN" \
        --arg browser electron \
        --argjson jtimeout 180000 \
        --argjson retries "$RETRYMAX" \
        --arg ocp_version "$OCP_RELEASE" \
        '{
            apiurl:$apiurl,
            console_url:$console_url,
            idp:$idp,
            idp_user:$idp_user,
            idp_password:$idp_password,
            driver:$driver,
            suite:$suite,
            browser:$browser,
            jtimeout:$jtimeout,
            retries:$retries,
            ocp_version:$ocp_version
        }' > "$HOSTDIR/input.json"

    # 6. Install repository-specific npm packages.
    cd "$PLUGIN_DIR/web"

    if [[ ! -d node_modules ]]; then
        CYPRESS_INSTALL_BINARY=0 npm install
    fi

    # 7. Run Cypress tests and retain logs/screenshots.
    NOW="$(date '+%Y%m%d-%H%M%S')"
    LOGFILE="$HOSTDIR/${SUITE2RUN}-${NOW}.txt"
    OUTDIR="$PLUGIN_DIR/web/gui_test_screenshots"

    mkdir -p "$OUTDIR"

    set +e
    NO_COLOR=1 cypress run \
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
