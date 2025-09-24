#!/usr/bin/env bash

# Incremental Hollow Node Addition Script
# This script adds hollow nodes in batches using deployments for easy scaling

set -o nounset
set -o pipefail

# Configuration Variables
BATCH_SIZE="${BATCH_SIZE:-5}"
MAX_BATCHES="${MAX_BATCHES:-4}"  # Total of 20 nodes (4 batches of 5)
WAIT_TIMEOUT="${WAIT_TIMEOUT:-120}"  # seconds to wait for nodes to become ready
KUBEMARK_IMAGE="${KUBEMARK_IMAGE:-k3sacr1.azurecr.io/kubemark:node-heartbeat-optimized-latest}"
PERFORMANCE_WAIT="${PERFORMANCE_WAIT:-30}"  # seconds to wait after batch before measuring performance
PERFORMANCE_TESTS="${PERFORMANCE_TESTS:-5}"  # number of API calls to test for performance measurement
NUM_DEPLOYMENTS="${NUM_DEPLOYMENTS:-1}"  # number of separate deployments to create

# Test namespace
TEST_NAMESPACE="kubemark-incremental-test"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
PURPLE='\033[0;35m'
NC='\033[0m' # No Color

# Function to print colored output
log_info() {
    echo -e "${GREEN}[INFO]${NC} $1"
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $1"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $1"
}

log_batch() {
    echo -e "${BLUE}[BATCH]${NC} $1"
}

log_success() {
    echo -e "${PURPLE}[SUCCESS]${NC} $1"
}

log_perf() {
    echo -e "${BLUE}[PERF]${NC} $1"
}

# Function to measure API server response time
measure_api_performance() {
    local batch_number="$1"
    local total_nodes="$2"

    log_perf "Measuring API server response time after batch $batch_number ($total_nodes nodes)..."

    # Array to store response times
    local response_times=()
    local failed_requests=0

    # Test different API endpoints
    local endpoints=(
        "get nodes"
        "get pods --all-namespaces"
        "get services --all-namespaces"
        "get nodes -l kubemark=true"
        "version"
    )

    echo "  Testing API endpoints:"
    for endpoint in "${endpoints[@]}"; do
        echo -n "    Testing: kubectl $endpoint ... "

        local endpoint_times=()
        local endpoint_failures=0

        # Run multiple tests for this endpoint
        for (( i=1; i<=PERFORMANCE_TESTS; i++ )); do
            local start_time=$(date +%s.%3N)
            if kubectl $endpoint >/dev/null 2>&1; then
                local end_time=$(date +%s.%3N)
                local response_time=$(echo "$end_time - $start_time" | bc -l)
                endpoint_times+=($response_time)
                response_times+=($response_time)
            else
                ((endpoint_failures++))
                ((failed_requests++))
            fi
        done

        # Calculate statistics for this endpoint
        if [[ ${#endpoint_times[@]} -gt 0 ]]; then
            local sum=0
            local min=${endpoint_times[0]}
            local max=${endpoint_times[0]}

            for time in "${endpoint_times[@]}"; do
                sum=$(echo "$sum + $time" | bc -l)
                if (( $(echo "$time < $min" | bc -l) )); then
                    min=$time
                fi
                if (( $(echo "$time > $max" | bc -l) )); then
                    max=$time
                fi
            done

            local avg=$(echo "scale=3; $sum / ${#endpoint_times[@]}" | bc -l)
            printf "avg: %.3fs, min: %.3fs, max: %.3fs" "$avg" "$min" "$max"

            if [[ $endpoint_failures -gt 0 ]]; then
                echo " (${endpoint_failures}/${PERFORMANCE_TESTS} failed)"
            else
                echo " ✓"
            fi
        else
            echo "ALL FAILED"
        fi
    done

    # Calculate overall statistics
    if [[ ${#response_times[@]} -gt 0 ]]; then
        local total_sum=0
        local overall_min=${response_times[0]}
        local overall_max=${response_times[0]}

        for time in "${response_times[@]}"; do
            total_sum=$(echo "$total_sum + $time" | bc -l)
            if (( $(echo "$time < $overall_min" | bc -l) )); then
                overall_min=$time
            fi
            if (( $(echo "$time > $overall_max" | bc -l) )); then
                overall_max=$time
            fi
        done

        local overall_avg=$(echo "scale=3; $total_sum / ${#response_times[@]}" | bc -l)
        local total_requests=$((${#endpoints[@]} * PERFORMANCE_TESTS))
        local success_rate=$(echo "scale=1; (($total_requests - $failed_requests) * 100) / $total_requests" | bc -l)

        log_perf "Overall Performance Summary:"
        log_perf "  Total Requests: $total_requests"
        log_perf "  Successful: $(($total_requests - $failed_requests))"
        log_perf "  Failed: $failed_requests"
        log_perf "  Success Rate: ${success_rate}%"
        log_perf "  Average Response Time: ${overall_avg}s"
        log_perf "  Min Response Time: ${overall_min}s"
        log_perf "  Max Response Time: ${overall_max}s"

        # Store performance data for final report
        echo "BATCH_${batch_number}_NODES_${total_nodes}_AVG_${overall_avg}_MIN_${overall_min}_MAX_${overall_max}_SUCCESS_${success_rate}" >> /tmp/kubemark_performance.log
    else
        log_perf "⚠️  All API requests failed!"
        echo "BATCH_${batch_number}_NODES_${total_nodes}_ALL_FAILED" >> /tmp/kubemark_performance.log
    fi

    echo ""
}

# Function to create kubeconfig for hollow nodes
create_hollow_node_kubeconfig() {
    local kubeconfig_path="/tmp/hollow-node-kubeconfig"
    # Use the Kubernetes service DNS name for reliable connectivity
    local api_server="https://172.20.0.1:443"
    local cluster_name=$(kubectl config view --minify -o jsonpath='{.clusters[0].name}')
    local ca_data=$(kubectl config view --minify --raw -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')

    log_info "Creating kubeconfig for hollow nodes to connect to internal API server: $api_server"

    # Create a service account for hollow nodes
    kubectl create serviceaccount hollow-node-sa -n "$TEST_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f -

    # Create a cluster role binding for the service account with necessary permissions
    cat <<EOF | kubectl apply -f -
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: hollow-node-incremental-role
rules:
- apiGroups: [""]
  resources: ["nodes"]
  verbs: ["create", "delete", "get", "list", "patch", "update", "watch"]
- apiGroups: [""]
  resources: ["nodes/status"]
  verbs: ["patch", "update"]
- apiGroups: [""]
  resources: ["nodes/proxy"]
  verbs: ["get", "list", "watch"]
- apiGroups: [""]
  resources: ["pods"]
  verbs: ["get", "list", "watch"]
- apiGroups: [""]
  resources: ["pods/status"]
  verbs: ["patch", "update"]
- apiGroups: [""]
  resources: ["services"]
  verbs: ["get", "list", "watch"]
- apiGroups: [""]
  resources: ["endpoints"]
  verbs: ["get", "list", "watch"]
- apiGroups: [""]
  resources: ["events"]
  verbs: ["create", "patch"]
- apiGroups: ["coordination.k8s.io"]
  resources: ["leases"]
  verbs: ["create", "delete", "get", "list", "patch", "update", "watch"]
- apiGroups: ["certificates.k8s.io"]
  resources: ["certificatesigningrequests"]
  verbs: ["create", "get", "list", "watch"]
- apiGroups: ["node.k8s.io"]
  resources: ["runtimeclasses"]
  verbs: ["get", "list", "watch"]
- apiGroups: ["storage.k8s.io"]
  resources: ["csinodes"]
  verbs: ["create", "delete", "get", "list", "patch", "update", "watch"]
- apiGroups: ["storage.k8s.io"]
  resources: ["csidrivers"]
  verbs: ["get", "list", "watch"]
- apiGroups: ["storage.k8s.io"]
  resources: ["volumeattachments"]
  verbs: ["get", "list", "watch"]
- apiGroups:
  - networking.k8s.io
  resources:
  - networkpolicies
  verbs:
  - get
  - list
  - watch
- apiGroups:
  - discovery.k8s.io
  resources:
  - endpointslices
  verbs:
  - get
  - list
  - watch
- apiGroups:
  - ""
  resources:
  - namespaces
  - services
  - pods
  - endpoints
  - nodes
  verbs:
  - get
  - list
  - watch
- apiGroups:
  - apiextensions.k8s.io
  resources:
  - customresourcedefinitions
  verbs:
  - list
  - watch
  - get
- apiGroups:
  - cilium.io
  resources:
  - ciliumbgppeeringpolicies
  - ciliumclusterwideenvoyconfigs
  - ciliumclusterwidenetworkpolicies
  - ciliumegressgatewaypolicies
  - ciliumendpoints
  - ciliumendpointslices
  - ciliumenvoyconfigs
  - ciliumidentities
  - ciliumlocalredirectpolicies
  - ciliumnetworkpolicies
  - ciliumnodes
  - ciliumnodeconfigs
  - ciliumloadbalancerippools
  - ciliumcidrgroups
  - ciliuml2announcementpolicies
  - ciliumpodippools
  - ciliumbgpnodeconfigs
  - ciliumbgpadvertisements
  - ciliumbgppeerconfigs
  verbs:
  - get
  - list
  - watch
- apiGroups:
  - cilium.io
  resources:
  - ciliumidentities
  - ciliumendpoints
  - ciliumnodes
  verbs:
  - create
- apiGroups:
  - cilium.io
  # To synchronize garbage collection of such resources
  resources:
  - ciliumidentities
  verbs:
  - update
- apiGroups:
  - cilium.io
  resources:
  - ciliumendpoints
  verbs:
  - delete
  - get
- apiGroups:
  - cilium.io
  resources:
  - ciliumnodes
  - ciliumnodes/status
  verbs:
  - get
  - update
- apiGroups:
  - cilium.io
  resources:
  - ciliumnetworkpolicies/status
  - ciliumclusterwidenetworkpolicies/status
  - ciliumendpoints/status
  - ciliumendpoints
  - ciliuml2announcementpolicies/status
  - ciliumbgpnodeconfigs/status
  verbs:
  - patch
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: hollow-node-incremental-binding
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: hollow-node-incremental-role
subjects:
- kind: ServiceAccount
  name: hollow-node-sa
  namespace: $TEST_NAMESPACE
EOF

    # Wait for service account token to be created
    log_info "Waiting for service account token..."
    sleep 5

    # Get the service account token
    local token_name=$(kubectl get serviceaccount hollow-node-sa -n "$TEST_NAMESPACE" -o jsonpath='{.secrets[0].name}' 2>/dev/null || echo "")
    local token=""

    # Try to get token from secret (older k8s versions) or create token (newer versions)
    if [[ -n "$token_name" ]]; then
        token=$(kubectl get secret "$token_name" -n "$TEST_NAMESPACE" -o jsonpath='{.data.token}' | base64 -d)
    else
        # For newer k8s versions, create a token directly
        token=$(kubectl create token hollow-node-sa -n "$TEST_NAMESPACE" --duration=24h)
    fi

    if [[ -z "$token" ]]; then
        log_error "Failed to get service account token"
        return 1
    fi

    # Create kubeconfig content
    cat > "$kubeconfig_path" <<EOF
apiVersion: v1
kind: Config
clusters:
- cluster:
    certificate-authority-data: $ca_data
    server: $api_server
  name: $cluster_name
contexts:
- context:
    cluster: $cluster_name
    user: hollow-node-user
  name: hollow-node-context
current-context: hollow-node-context
users:
- name: hollow-node-user
  user:
    token: $token
EOF

    # Create the secret with the kubeconfig
    kubectl create secret generic hollow-node-kubeconfig \
        --from-file=kubeconfig="$kubeconfig_path" \
        -n "$TEST_NAMESPACE" \
        --dry-run=client -o yaml | kubectl apply -f -

    # Cleanup temp file
    rm -f "$kubeconfig_path"

    log_info "Kubeconfig secret created for hollow nodes"
}

# Function to create or scale the hollow node deployment
create_hollow_node_batch() {
    local batch_number="$1"
    local total_replicas=$(( batch_number * BATCH_SIZE ))

    log_batch "Creating/scaling batch $batch_number: targeting $total_replicas total hollow nodes"

    # Create or update the deployment
    cat <<EOF | kubectl apply -f -
apiVersion: apps/v1
kind: Deployment
metadata:
  name: hollow-node-deployment
  namespace: $TEST_NAMESPACE
  labels:
    app: hollow-node
spec:
  replicas: $total_replicas
  selector:
    matchLabels:
      app: hollow-node
  template:
    metadata:
      labels:
        app: hollow-node
        batch: "batch-$batch_number"
    spec:
      serviceAccountName: hollow-node-sa
      # schedulerName: min-scheduler
      # imagePullSecrets:
      # - name: acr-test-secret
      affinity:
        nodeAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            nodeSelectorTerms:
            - matchExpressions:
              - key: node-role.kubernetes.io/master
                operator: DoesNotExist
              - key: node-role.kubernetes.io/control-plane
                operator: DoesNotExist
              - key: kubemark
                operator: DoesNotExist
              - key: node-role.kubernetes.io/worker
                operator: Exists
        podAntiAffinity:
          preferredDuringSchedulingIgnoredDuringExecution:
          - weight: 100
            podAffinityTerm:
              labelSelector:
                matchLabels:
                  app: hollow-node
              topologyKey: kubernetes.io/hostname
      volumes:
      - name: kubeconfig-volume
        secret:
          secretName: hollow-node-kubeconfig
      - name: logs-volume
        emptyDir: {}
      containers:
      - name: hollow-kubelet
        image: $KUBEMARK_IMAGE
        env:
        - name: NODE_NAME
          valueFrom:
            fieldRef:
              fieldPath: metadata.name
        - name: POD_NAMESPACE
          valueFrom:
            fieldRef:
              fieldPath: metadata.namespace
        - name: BATCH_NUMBER
          value: "$batch_number"
        command: [
          "/go-runner",
          "-log-file=/var/log/kubelet-\$(NODE_NAME).log",
          "-also-stdout=true",
          "/kubemark",
          "--morph=kubelet",
          "--name=\$(NODE_NAME)",
          "--kubeconfig=/kubeconfig/kubeconfig",
          "--node-labels=kubemark=true,incremental-test=true,batch=batch-$batch_number",
          "--max-pods=110",
          "--use-host-image-service=false",
          "--v=4"
        ]
        volumeMounts:
        - name: kubeconfig-volume
          mountPath: /kubeconfig
          readOnly: true
        - name: logs-volume
          mountPath: /var/log
        resources:
          requests:
            cpu: "20m"
            memory: "50Mi"
          limits:
            cpu: "100m"
            memory: "200Mi"
      - name: hollow-proxy
        image: $KUBEMARK_IMAGE
        env:
        - name: NODE_NAME
          valueFrom:
            fieldRef:
              fieldPath: metadata.name
        - name: POD_NAMESPACE
          valueFrom:
            fieldRef:
              fieldPath: metadata.namespace
        - name: BATCH_NUMBER
          value: "$batch_number"
        command: [
          "/go-runner",
          "-log-file=/var/log/kubeproxy-\$(NODE_NAME).log",
          "-also-stdout=true",
          "/kubemark",
          "--morph=proxy",
          "--name=\$(NODE_NAME)",
          "--kubeconfig=/kubeconfig/kubeconfig",
          "--v=4"
        ]
        volumeMounts:
        - name: kubeconfig-volume
          mountPath: /kubeconfig
          readOnly: true
        - name: logs-volume
          mountPath: /var/log
        resources:
          requests:
            cpu: "10m"
            memory: "25Mi"
          limits:
            cpu: "50m"
            memory: "100Mi"
      - name: hollow-cilium-0
        args:
        - export K8S_NODE_NAME="${POD_NAME}-0"; exec cilium-agent --debug=true --ipam=kubernetes
          --enable-ipv6=false --monitor-aggregation=None --disable-endpoint-crd --enable-policy=never
          --kube-proxy-replacement=true --enable-l7-proxy=false
        command:
        - /bin/sh
        - -c
        env:
        - name: POD_NAME
          valueFrom:
            fieldRef:
              apiVersion: v1
              fieldPath: metadata.name
        - name: CONTAINER_INDEX
          value: "0"
        - name: CILIUM_K8S_NAMESPACE
          value: kubemark-incremental-test
        - name: KUBERNETES_SERVICE_HOST
          value: 172.20.0.1
        - name: KUBERNETES_SERVICE_PORT
          value: "443"
        image: acnpublic.azurecr.io/jshr-cilium/cilium:1.19dev-jshr-disablenetpol.0
        imagePullPolicy: IfNotPresent
        resources:
          requests:
            cpu: 30m
            memory: 75Mi
        securityContext:
          privileged: true
        terminationMessagePath: /dev/termination-log
        terminationMessagePolicy: File
        volumeMounts:
        - mountPath: /kubeconfig
          name: kubeconfig-volume
          readOnly: true
        - mountPath: /var/log
          name: logs-volume
      restartPolicy: Always
EOF

    log_batch "Deployment updated to $total_replicas replicas for batch $batch_number"
}

# Function to create multiple hollow node deployments
create_multiple_deployments() {
    local deployments_count="$1"

    log_info "Checking for existing deployments and creating $deployments_count separate hollow node deployments..."

    # Check existing deployments and their replica counts
    local existing_deployments=()
    local created_count=0
    local skipped_count=0

    for (( i=1; i<=deployments_count; i++ )); do
        local deployment_name="hollow-node-deployment-$i"

        # Check if deployment already exists
        if kubectl get deployment "$deployment_name" -n "$TEST_NAMESPACE" >/dev/null 2>&1; then
            local current_replicas=$(kubectl get deployment "$deployment_name" -n "$TEST_NAMESPACE" -o jsonpath='{.spec.replicas}' 2>/dev/null || echo "0")
            log_info "Deployment $deployment_name already exists with $current_replicas replicas - skipping"
            existing_deployments+=("$deployment_name:$current_replicas")
            ((skipped_count++))
            continue
        fi

        log_info "Creating deployment $i/$deployments_count: $deployment_name"

        cat <<EOF | kubectl apply -f -
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $deployment_name
  namespace: $TEST_NAMESPACE
  labels:
    app: hollow-node
    deployment-group: hollow-node-group
    deployment-index: "$i"
spec:
  replicas: 0
  selector:
    matchLabels:
      app: hollow-node
      deployment-name: $deployment_name
  template:
    metadata:
      labels:
        app: hollow-node
        deployment-name: $deployment_name
        deployment-index: "$i"
    spec:
      serviceAccountName: hollow-node-sa
      # schedulerName: min-scheduler
      # imagePullSecrets:
      # - name: acr-test-secret
      affinity:
        nodeAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            nodeSelectorTerms:
            - matchExpressions:
              - key: node-role.kubernetes.io/master
                operator: DoesNotExist
              - key: node-role.kubernetes.io/control-plane
                operator: DoesNotExist
              - key: kubemark
                operator: DoesNotExist
              - key: node-role.kubernetes.io/worker
                operator: Exists
        podAntiAffinity:
          preferredDuringSchedulingIgnoredDuringExecution:
          - weight: 100
            podAffinityTerm:
              labelSelector:
                matchLabels:
                  app: hollow-node
              topologyKey: kubernetes.io/hostname
      volumes:
      - name: kubeconfig-volume
        secret:
          secretName: hollow-node-kubeconfig
      - name: logs-volume
        emptyDir: {}
      containers:
      - name: hollow-kubelet
        image: $KUBEMARK_IMAGE
        env:
        - name: NODE_NAME
          valueFrom:
            fieldRef:
              fieldPath: metadata.name
        - name: POD_NAMESPACE
          valueFrom:
            fieldRef:
              fieldPath: metadata.namespace
        - name: DEPLOYMENT_INDEX
          value: "$i"
        command: [
          "/go-runner",
          "-log-file=/var/log/kubelet-\$(NODE_NAME).log",
          "-also-stdout=true",
          "/kubemark",
          "--morph=kubelet",
          "--name=\$(NODE_NAME)",
          "--kubeconfig=/kubeconfig/kubeconfig",
          "--node-labels=kubemark=true,deployment-index=$i,deployment-name=$deployment_name",
          "--max-pods=110",
          "--use-host-image-service=false",
          "--v=4"
        ]
        volumeMounts:
        - name: kubeconfig-volume
          mountPath: /kubeconfig
          readOnly: true
        - name: logs-volume
          mountPath: /var/log
        resources:
          requests:
            cpu: "20m"
            memory: "50Mi"
          limits:
            cpu: "100m"
            memory: "200Mi"
      - name: hollow-proxy
        image: $KUBEMARK_IMAGE
        env:
        - name: NODE_NAME
          valueFrom:
            fieldRef:
              fieldPath: metadata.name
        - name: POD_NAMESPACE
          valueFrom:
            fieldRef:
              fieldPath: metadata.namespace
        - name: DEPLOYMENT_INDEX
          value: "$i"
        command: [
          "/go-runner",
          "-log-file=/var/log/kubeproxy-\$(NODE_NAME).log",
          "-also-stdout=true",
          "/kubemark",
          "--morph=proxy",
          "--name=\$(NODE_NAME)",
          "--kubeconfig=/kubeconfig/kubeconfig",
          "--v=4"
        ]
        volumeMounts:
        - name: kubeconfig-volume
          mountPath: /kubeconfig
          readOnly: true
        - name: logs-volume
          mountPath: /var/log
        resources:
          requests:
            cpu: "10m"
            memory: "25Mi"
          limits:
            cpu: "50m"
            memory: "100Mi"
      - name: hollow-cilium
        args:
        - "exec cilium-agent --debug=true --ipam=kubernetes --enable-ipv6=false --monitor-aggregation=None --disable-endpoint-crd --enable-policy=never --kube-proxy-replacement=true --enable-l7-proxy=false"
        command:
        - /bin/sh
        - -c
        env:
        - name: K8S_NODE_NAME
          valueFrom:
            fieldRef:
              apiVersion: v1
              fieldPath: metadata.name
        - name: CONTAINER_INDEX
          value: "$i"
        - name: CILIUM_K8S_NAMESPACE
          value: kubemark-incremental-test
        - name: KUBERNETES_SERVICE_HOST
          value: 172.20.0.1
        - name: KUBERNETES_SERVICE_PORT
          value: "443"
        image: acnpublic.azurecr.io/jshr-cilium/cilium:1.19dev-jshr-disablenetpol.0
        imagePullPolicy: IfNotPresent
        resources:
          requests:
            cpu: 30m
            memory: 75Mi
        securityContext:
          privileged: true
        terminationMessagePath: /dev/termination-log
        terminationMessagePolicy: File
        volumeMounts:
        - mountPath: /kubeconfig
          name: kubeconfig-volume
          readOnly: true
        - mountPath: /var/log
          name: logs-volume
      restartPolicy: Always
EOF
        ((created_count++))
    done

    # Summary of what happened
    log_success "✅ Deployment operation completed!"
    log_info "  Created: $created_count new deployments"
    log_info "  Skipped: $skipped_count existing deployments"

    if [[ ${#existing_deployments[@]} -gt 0 ]]; then
        log_info "Existing deployments preserved with their current replica counts:"
        for deployment_info in "${existing_deployments[@]}"; do
            local name=$(echo "$deployment_info" | cut -d: -f1)
            local replicas=$(echo "$deployment_info" | cut -d: -f2)
            echo "    $name: $replicas replicas"
        done
    fi

    echo ""
    log_info "You can now scale deployments manually:"
    for (( i=1; i<=deployments_count; i++ )); do
        echo "  kubectl scale deployment hollow-node-deployment-$i --replicas=N -n $TEST_NAMESPACE"
    done
    echo ""
    echo "Or scale all deployments at once:"
    echo "  kubectl get deployments -n $TEST_NAMESPACE -l deployment-group=hollow-node-group -o name | xargs -I {} kubectl scale {} --replicas=N -n $TEST_NAMESPACE"
}

wait_for_hollow_nodes() {
    local expected_total="$1"
    local timeout="$2"
    local start_time=$(date +%s)

    log_info "Waiting up to ${timeout}s for $expected_total hollow nodes to become ready..."

    while [[ $(($(date +%s) - start_time)) -lt $timeout ]]; do
        local registered_nodes=$(kubectl get nodes -l kubemark=true --no-headers 2>/dev/null | wc -l)
        local ready_nodes=$(kubectl get nodes -l kubemark=true --no-headers 2>/dev/null | grep ' Ready ' | wc -l)

        log_info "Progress: $ready_nodes/$expected_total nodes ready ($registered_nodes registered)"

        if [[ $ready_nodes -ge $expected_total ]]; then
            log_success "✅ All $expected_total hollow nodes are ready!"
            return 0
        fi

        sleep 10
    done

    local final_ready=$(kubectl get nodes -l kubemark=true --no-headers 2>/dev/null | grep ' Ready ' | wc -l)
    log_warn "⚠️  Timeout waiting for hollow nodes. Only $final_ready/$expected_total nodes are ready"
    return 1
}

# Function to show current status
show_status() {
    local batch_number="$1"
    local total_expected=$(( batch_number * BATCH_SIZE ))

    echo ""
    log_info "=== STATUS AFTER BATCH $batch_number ==="

    # Show deployment status
    if kubectl get deployment hollow-node-deployment -n "$TEST_NAMESPACE" >/dev/null 2>&1; then
        local deployment_status=$(kubectl get deployment hollow-node-deployment -n "$TEST_NAMESPACE" --no-headers 2>/dev/null || echo "N/A N/A N/A N/A")
        log_info "Deployment: $deployment_status"

        local ready_replicas=$(kubectl get deployment hollow-node-deployment -n "$TEST_NAMESPACE" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "0")
        local available_replicas=$(kubectl get deployment hollow-node-deployment -n "$TEST_NAMESPACE" -o jsonpath='{.status.availableReplicas}' 2>/dev/null || echo "0")
        local replicas=$(kubectl get deployment hollow-node-deployment -n "$TEST_NAMESPACE" -o jsonpath='{.spec.replicas}' 2>/dev/null || echo "0")

        log_info "Deployment Replicas: $ready_replicas ready, $available_replicas available, $replicas desired"
    fi

    # Show pod status
    local total_pods=$(kubectl get pods -n "$TEST_NAMESPACE" --no-headers 2>/dev/null | wc -l)
    local running_pods=$(kubectl get pods -n "$TEST_NAMESPACE" --no-headers 2>/dev/null | grep -c " Running " || echo "0")
    local failed_pods=$(kubectl get pods -n "$TEST_NAMESPACE" --no-headers 2>/dev/null | grep -c " Error\|Failed\|CrashLoopBackOff " || echo "0")

    log_info "Pods: $total_pods total, $running_pods running, $failed_pods failed"

    # Show node status
    local registered_nodes=$(kubectl get nodes -l kubemark=true --no-headers 2>/dev/null | wc -l)
    local ready_nodes=$(kubectl get nodes -l kubemark=true --no-headers 2>/dev/null | grep ' Ready ' | wc -l)

    log_info "Nodes: $ready_nodes/$total_expected ready ($registered_nodes registered)"

    echo ""
}

# Function to cleanup test resources
cleanup_test() {
    log_info "Cleaning up incremental test resources..."

    # Delete all hollow node deployments
    log_info "Deleting hollow node deployments..."
    if [[ $NUM_DEPLOYMENTS -gt 1 ]]; then
        for (( i=1; i<=NUM_DEPLOYMENTS; i++ )); do
            kubectl delete deployment "hollow-node-deployment-$i" -n "$TEST_NAMESPACE" --ignore-not-found=true --timeout=60s
        done
    else
        kubectl delete deployment hollow-node-deployment -n "$TEST_NAMESPACE" --ignore-not-found=true --timeout=60s
    fi

    # Force delete any remaining pods
    log_info "Force deleting any remaining pods..."
    kubectl get pods -n "$TEST_NAMESPACE" --no-headers 2>/dev/null | awk '{print $1}' | xargs -r kubectl delete pod -n "$TEST_NAMESPACE" --force --grace-period=0 --ignore-not-found=true

    # Remove hollow nodes from cluster
    log_info "Removing hollow nodes from cluster..."
    kubectl get nodes -l kubemark=true --no-headers 2>/dev/null | awk '{print $1}' | xargs -r kubectl delete node --ignore-not-found=true

    # Clean up RBAC
    kubectl delete clusterrolebinding hollow-node-incremental-binding --ignore-not-found=true
    kubectl delete clusterrole hollow-node-incremental-role --ignore-not-found=true

    # Delete namespace (this will clean up any remaining resources)
    log_info "Deleting namespace..."
    kubectl delete namespace "$TEST_NAMESPACE" --ignore-not-found=true --timeout=60s

    log_info "Cleanup completed"
}

# Function to setup initial environment
setup_environment() {
    log_info "Setting up environment for incremental hollow node test..."

    # Create namespace if it doesn't exist
    kubectl create namespace "$TEST_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f -

    # Wait for namespace to be fully ready
    sleep 2

    # Copy ACR secret if available
    if kubectl get secret acr-test-secret -n default >/dev/null 2>&1; then
        log_info "Copying ACR secret for image pull authentication..."
        kubectl get secret acr-test-secret -n default -o yaml | \
        sed "s/namespace: default/namespace: $TEST_NAMESPACE/" | \
        kubectl apply -f -
    elif kubectl get secret acr-secret -n default >/dev/null 2>&1; then
        log_info "Copying ACR secret for image pull authentication..."
        kubectl get secret acr-secret -n default -o yaml | \
        sed "s/namespace: default/namespace: $TEST_NAMESPACE/" | \
        sed "s/name: acr-secret/name: acr-test-secret/" | \
        kubectl apply -f -
    else
        log_warn "No ACR secret found in default namespace. Image pull may fail for private registries."
    fi

    # Create kubeconfig for hollow nodes
    create_hollow_node_kubeconfig
}

# Main function
main() {
    echo "🚀 Starting Incremental Hollow Node Addition Test"
    echo "Configuration:"
    echo "  Batch Size: $BATCH_SIZE nodes per batch"
    echo "  Max Batches: $MAX_BATCHES batches"
    echo "  Total Nodes: $(( MAX_BATCHES * BATCH_SIZE )) nodes"
    echo "  Wait Timeout: ${WAIT_TIMEOUT}s per batch"
    echo "  Performance Wait: ${PERFORMANCE_WAIT}s before measuring"
    echo "  Performance Tests: ${PERFORMANCE_TESTS} calls per endpoint"
    echo "  Kubemark Image: $KUBEMARK_IMAGE"
    echo ""

    # Initialize performance log
    rm -f /tmp/kubemark_performance.log

    # Parse command line arguments
    while [[ $# -gt 0 ]]; do
        case $1 in
            --batch-size)
                BATCH_SIZE="$2"
                shift 2
                ;;
            --max-batches)
                MAX_BATCHES="$2"
                shift 2
                ;;
            --num-deployments)
                NUM_DEPLOYMENTS="$2"
                shift 2
                ;;
            --timeout)
                WAIT_TIMEOUT="$2"
                shift 2
                ;;
            --perf-wait)
                PERFORMANCE_WAIT="$2"
                shift 2
                ;;
            --perf-tests)
                PERFORMANCE_TESTS="$2"
                shift 2
                ;;
            --cleanup-only)
                cleanup_test
                exit 0
                ;;
            -h|--help)
                cat <<EOF
Usage: $0 [OPTIONS]

This script adds hollow nodes incrementally in batches using deployments,
waiting for each batch to become ready before adding the next batch.

OPTIONS:
  --batch-size NUM        Number of nodes per batch (default: $BATCH_SIZE)
  --max-batches NUM       Maximum number of batches (default: $MAX_BATCHES)
  --num-deployments NUM   Number of separate deployments to create (default: $NUM_DEPLOYMENTS)
  --timeout SECONDS       Timeout to wait for each batch (default: $WAIT_TIMEOUT)
  --perf-wait SECONDS     Wait time before measuring performance (default: $PERFORMANCE_WAIT)
  --perf-tests NUM        Number of API calls per endpoint for performance test (default: $PERFORMANCE_TESTS)
  --cleanup-only          Only cleanup test resources
  -h, --help              Show this help

ENVIRONMENT VARIABLES:
  KUBEMARK_IMAGE          Kubemark docker image to use (default: $KUBEMARK_IMAGE)

EXAMPLES:
  $0                                      # Default: 4 batches of 5 nodes each in 1 deployment
  $0 --batch-size 3 --max-batches 5      # 5 batches of 3 nodes each in 1 deployment
  $0 --num-deployments 10                 # Create 10 separate deployments for manual scaling
  $0 --num-deployments 5 --batch-size 0  # Create 5 deployments with 0 replicas each
  $0 --timeout 180                       # Wait up to 3 minutes per batch
  $0 --perf-wait 60 --perf-tests 10      # Wait 60s before perf test, 10 calls per endpoint
  $0 --cleanup-only                      # Cleanup only

DEPLOYMENT MODES:
  Single Deployment Mode (--num-deployments 1, default):
    - Creates one deployment and scales it incrementally through batches
    - Good for testing incremental scaling behavior
    - Use: kubectl scale deployment hollow-node-deployment --replicas=N -n $TEST_NAMESPACE

  Multiple Deployment Mode (--num-deployments > 1):
    - Creates multiple separate deployments with 0 replicas each
    - Good for manual scaling and load distribution testing
    - Scale individual: kubectl scale deployment hollow-node-deployment-1 --replicas=N -n $TEST_NAMESPACE
    - Scale all: kubectl get deployments -n $TEST_NAMESPACE -l deployment-group=hollow-node-group -o name | xargs -I {} kubectl scale {} --replicas=N -n $TEST_NAMESPACE
EOF
                exit 0
                ;;
            *)
                log_error "Unknown option: $1"
                exit 1
                ;;
        esac
    done

    # Setup environment
    setup_environment

    # Check if we should create multiple deployments or run the incremental batching
    if [[ $NUM_DEPLOYMENTS -gt 1 ]]; then
        log_info "Multiple deployment mode: Creating $NUM_DEPLOYMENTS separate deployments"
        create_multiple_deployments "$NUM_DEPLOYMENTS"
        log_info "Deployments created successfully! You can now scale them manually."
        echo ""
        log_info "To see all deployments: kubectl get deployments -n $TEST_NAMESPACE -l deployment-group=hollow-node-group"
        echo ""
        return 0
    fi

    # Original incremental batch logic for single deployment mode
    # Add batches incrementally
    for (( batch=1; batch<=MAX_BATCHES; batch++ )); do
        local total_expected=$(( batch * BATCH_SIZE ))

        echo "📦 Processing Batch $batch/$MAX_BATCHES"

        # Create the batch
        create_hollow_node_batch "$batch"

        # Wait for this batch to become ready
        if wait_for_hollow_nodes "$total_expected" "$WAIT_TIMEOUT"; then
            log_success "✅ Batch $batch completed successfully!"
        else
            log_warn "⚠️  Batch $batch did not fully complete, but continuing..."
        fi

        # Show current status
        show_status "$batch"

        # Wait before measuring performance to let things stabilize
        if [[ $PERFORMANCE_WAIT -gt 0 ]]; then
            log_info "Waiting ${PERFORMANCE_WAIT}s for system to stabilize before measuring performance..."
            sleep "$PERFORMANCE_WAIT"
        fi

        # Measure API server performance
        measure_api_performance "$batch" "$total_expected"

        # Brief pause before next batch (except for the last batch)
        if [[ $batch -lt $MAX_BATCHES ]]; then
            log_info "Waiting 10 seconds before next batch..."
            sleep 10
        fi
    done

    # Final summary
    echo ""
    log_success "🎯 Incremental hollow node addition completed!"
    echo ""
    log_info "Final Summary:"
    local final_ready=$(kubectl get nodes -l kubemark=true --no-headers 2>/dev/null | grep ' Ready ' | wc -l)
    local final_total=$(( MAX_BATCHES * BATCH_SIZE ))
    log_info "  Target: $final_total hollow nodes"
    log_info "  Achieved: $final_ready ready nodes"

    if [[ $final_ready -eq $final_total ]]; then
        log_success "  ✅ All nodes successfully added!"
    else
        log_warn "  ⚠️  Only $final_ready/$final_total nodes became ready"
    fi

    # Display performance summary
    if [[ -f /tmp/kubemark_performance.log ]]; then
        echo ""
        log_perf "📊 Performance Summary Across All Batches:"
        echo ""
        printf "%-8s %-8s %-12s %-12s %-12s %-12s\n" "Batch" "Nodes" "Avg(s)" "Min(s)" "Max(s)" "Success%"
        echo "------------------------------------------------------------"

        while IFS= read -r line; do
            if [[ $line =~ BATCH_([0-9]+)_NODES_([0-9]+)_AVG_([0-9.]+)_MIN_([0-9.]+)_MAX_([0-9.]+)_SUCCESS_([0-9.]+) ]]; then
                printf "%-8s %-8s %-12s %-12s %-12s %-12s\n" \
                    "${BASH_REMATCH[1]}" \
                    "${BASH_REMATCH[2]}" \
                    "${BASH_REMATCH[3]}" \
                    "${BASH_REMATCH[4]}" \
                    "${BASH_REMATCH[5]}" \
                    "${BASH_REMATCH[6]}"
            elif [[ $line =~ BATCH_([0-9]+)_NODES_([0-9]+)_ALL_FAILED ]]; then
                printf "%-8s %-8s %-12s %-12s %-12s %-12s\n" \
                    "${BASH_REMATCH[1]}" \
                    "${BASH_REMATCH[2]}" \
                    "FAILED" "FAILED" "FAILED" "0.0"
            fi
        done < /tmp/kubemark_performance.log

        echo ""
        log_perf "Performance data saved to: /tmp/kubemark_performance.log"
    fi

    echo ""
    log_info "To see the nodes: kubectl get nodes -l kubemark=true"
    log_info "To see the pods: kubectl get pods -n $TEST_NAMESPACE"
    log_info "To see the deployment: kubectl get deployment hollow-node-deployment -n $TEST_NAMESPACE"
    echo "  Number of Deployments: $NUM_DEPLOYMENTS"
    log_info "To scale manually: kubectl scale deployment hollow-node-deployment --replicas=N -n $TEST_NAMESPACE"
    log_info "To cleanup: $0 --cleanup-only"
    echo ""
}

# Check prerequisites
if ! command -v kubectl &> /dev/null; then
    log_error "kubectl is required but not found"
    exit 1
fi

if ! command -v bc &> /dev/null; then
    log_error "bc (calculator) is required but not found. Please install bc package."
    exit 1
fi

if ! kubectl cluster-info &> /dev/null; then
    log_error "Cannot access Kubernetes cluster"
    exit 1
fi

# Run main function with all arguments
main "$@"
