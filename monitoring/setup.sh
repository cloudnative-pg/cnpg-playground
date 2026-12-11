#!/usr/bin/env bash
##
## Copyright © contributors to CloudNativePG, established as
## CloudNativePG a Series of LF Projects, LLC.
##
## Licensed under the Apache License, Version 2.0 (the "License");
## you may not use this file except in compliance with the License.
## You may obtain a copy of the License at
##
##     http://www.apache.org/licenses/LICENSE-2.0
##
## Unless required by applicable law or agreed to in writing, software
## distributed under the License is distributed on an "AS IS" BASIS,
## WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
## See the License for the specific language governing permissions and
## limitations under the License.
##
## SPDX-License-Identifier: Apache-2.0
##

#
# Setup a Prometheus/Grafana stack on infrastructure nodes
#
# This script installs and configures the Prometheus and Grafana operators.
# When run without arguments, it automatically detects all cnpg-playground
# Kind clusters in your environment and deploys the monitoring stack for each.
# To install monitoring for specific regions only, pass the region names as arguments.
#

# Source the common setup script
# shellcheck source=scripts/common.sh
source "$(cd "$(dirname "$0")/.." && pwd)/scripts/common.sh"

# --- Main Logic ---
# Determine regions from arguments, or auto-detect if none are provided
detect_running_regions "$@"

# Add a target port for the port-forward, the port will be incremeted by 1 for each region
port=3001

for region in "${REGIONS[@]}"; do
    echo "-------------------------------------------------------------"
    echo " 🔥 Provisioning Prometheus resources for region: ${region}"
    echo "-------------------------------------------------------------"

    CONTEXT_NAME=$(get_cluster_context "${region}")

    # Deploy the Prometheus operator in the playground Kubernetes clusters
    kubectl --context ${CONTEXT_NAME} create ns prometheus-operator || true
    kubectl kustomize ${REPO_ROOT}/monitoring/prometheus-operator |
        kubectl --context ${CONTEXT_NAME} apply --force-conflicts --server-side -f -

    # The ServiceMonitors below need these CRDs
    kubectl --context ${CONTEXT_NAME} wait --for condition=established --timeout=60s \
        crd/servicemonitors.monitoring.coreos.com crd/prometheusrules.monitoring.coreos.com

    # Metrics the CloudNativePG dashboard needs besides the PostgreSQL ones
    kubectl kustomize ${REPO_ROOT}/monitoring/kube-state-metrics |
        kubectl --context ${CONTEXT_NAME} apply --force-conflicts --server-side -f -
    kubectl kustomize ${REPO_ROOT}/monitoring/node-exporter |
        kubectl --context ${CONTEXT_NAME} apply --force-conflicts --server-side -f -

    # We make sure that monitoring workloads are deployed in the infrastructure node.
    kubectl kustomize ${REPO_ROOT}/monitoring/prometheus-instance |
        kubectl --context=${CONTEXT_NAME} apply --force-conflicts --server-side -f -
    kubectl --context=${CONTEXT_NAME} -n prometheus-operator \
        patch deployment prometheus-operator \
        --type='merge' \
        --patch='{"spec":{"template":{"spec":{"tolerations":[{"key":"node-role.kubernetes.io/infra","operator":"Exists","effect":"NoSchedule"}],"nodeSelector":{"node-role.kubernetes.io/infra":""}}}}}'

    # Kind does not give Prometheus a kubelet Endpoints object to scrape, so create one
    kubectl --context=${CONTEXT_NAME} apply -f ${REPO_ROOT}/monitoring/prometheus-instance/servicemonitor-kubelet.yaml
    NODE_IPS=$(kubectl --context ${CONTEXT_NAME} get nodes -o jsonpath='{range .items[*]}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}')
    cat <<EOF | kubectl --context=${CONTEXT_NAME} apply -f -
apiVersion: v1
kind: Endpoints
metadata:
  name: kubelet
  namespace: kube-system
  labels:
    app.kubernetes.io/name: kubelet
subsets:
- addresses:
$(for ip in ${NODE_IPS}; do echo "  - ip: ${ip}"; done)
  ports:
  - name: https-metrics
    port: 10250
    protocol: TCP
EOF

    echo "-------------------------------------------------------------"
    echo " 📈 Provisioning Grafana resources for region: ${region}"
    echo "-------------------------------------------------------------"

    # Deploying Grafana operator
    kubectl --context ${CONTEXT_NAME} apply --force-conflicts --server-side \
        -f "https://github.com/grafana/grafana-operator/releases/download/${GRAFANA_OPERATOR_VERSION}/kustomize-cluster_scoped.yaml"
    kubectl --context ${CONTEXT_NAME} -n grafana \
        patch deployment grafana-operator-controller-manager \
        --type='merge' \
        --patch='{"spec":{"template":{"spec":{"tolerations":[{"key":"node-role.kubernetes.io/infra","operator":"Exists","effect":"NoSchedule"}],"nodeSelector":{"node-role.kubernetes.io/infra":""}}}}}'

    # Creating Grafana instance and dashboards
    kubectl kustomize ${REPO_ROOT}/monitoring/grafana/ |
        kubectl --context ${CONTEXT_NAME} apply -f -

    # Restart the operator
    if kubectl get ns cnpg-system &>/dev/null; then
        kubectl rollout restart deployment -n cnpg-system cnpg-controller-manager
        kubectl rollout status deployment -n cnpg-system cnpg-controller-manager
    fi

    echo "-----------------------------------------------------------------------------------------------------------------"
    echo " ⏩ To forward the Grafana service for region: ${region} to your localhost"
    echo " Wait for the Grafana service to be created and then forward the service"
    echo ""
    echo " kubectl port-forward service/grafana-service ${port}:3000 -n grafana --context ${CONTEXT_NAME}"
    echo ""
    echo " You can then connect to the Grafana GUI using"
    echo " http://localhost:${port}"
    echo " The default password for the user admin is 'admin'. You will be prompted to change the password on the first login."
    echo "-----------------------------------------------------------------------------------------------------------------"
    # increment target port by 1
    ((port++))
done
