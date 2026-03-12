#!/bin/bash

set -e

SSH_KEY="$HOME/.ssh/primary"
MASTER_IP="209.38.221.202"
NAMESPACE="zigchain-remote"
IMAGE="bilal0055/zigchain-node-cosmovisor:v3.0.0-cosmovisor"
COSMOVISOR_SOURCE="/root/zigchain-node"
HAPROXY_CFG="/etc/haproxy/haproxy.cfg"
K3S_VERSION="v1.34.3+k3s1"

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

echo -e "${GREEN}===============================${NC}"
echo -e "${GREEN}  ZigChain Node Deployer${NC}"
echo -e "${GREEN}===============================${NC}"
echo ""

read -p "Enter server IP to deploy nodes on: " TARGET_IP
read -p "How many nodes to deploy? " NODE_COUNT

if [[ -z "$TARGET_IP" || -z "$NODE_COUNT" ]]; then
  echo -e "${RED}Error: IP and node count are required.${NC}"
  exit 1
fi

# ─── STEP 1: Connect to target server ────────────────────────────────────────
echo -e "\n${YELLOW}[1/8] Connecting to server $TARGET_IP...${NC}"
TARGET_HOSTNAME=$(ssh -i $SSH_KEY root@$TARGET_IP "hostname" 2>/dev/null)
if [[ -z "$TARGET_HOSTNAME" ]]; then
  echo -e "${RED}Error: Cannot connect to $TARGET_IP. Check SSH key and IP.${NC}"
  exit 1
fi
echo -e "     Hostname: $TARGET_HOSTNAME ✓"

# ─── STEP 2: Check if server is already a K3s worker, join if not ────────────
echo -e "\n${YELLOW}[2/8] Checking K3s cluster membership...${NC}"

ALREADY_JOINED=$(ssh -i $SSH_KEY root@$MASTER_IP \
  "kubectl get nodes -o wide | grep '$TARGET_IP'" 2>/dev/null || true)

if [[ -n "$ALREADY_JOINED" ]]; then
  echo -e "     $TARGET_IP is already a K3s worker node ✓"
else
  echo -e "     $TARGET_IP is NOT in the cluster — joining as worker node..."

  # Get K3s token from master
  K3S_TOKEN=$(ssh -i $SSH_KEY root@$MASTER_IP \
    "cat /var/lib/rancher/k3s/server/node-token")

  if [[ -z "$K3S_TOKEN" ]]; then
    echo -e "${RED}Error: Could not get K3s token from master.${NC}"
    exit 1
  fi
  echo -e "     Got K3s token ✓"

  # Install K3s agent on target server
  echo -e "     Installing K3s agent on $TARGET_IP..."
  ssh -i $SSH_KEY root@$TARGET_IP "
    # Check if k3s is already installed
    if command -v k3s &>/dev/null; then
      echo 'K3s already installed, checking if agent is running...'
      if systemctl is-active --quiet k3s-agent; then
        echo 'K3s agent already running'
        exit 0
      fi
    fi

    # Install K3s as agent
    curl -sfL https://get.k3s.io | \
      INSTALL_K3S_VERSION=${K3S_VERSION} \
      K3S_URL=https://${MASTER_IP}:6443 \
      K3S_TOKEN=${K3S_TOKEN} \
      sh -s - agent

    echo 'K3s agent installed'
  "

  # Wait for node to appear in cluster
  echo -e "     Waiting for $TARGET_HOSTNAME to join cluster..."
  for attempt in $(seq 1 24); do
    NODE_STATUS=$(ssh -i $SSH_KEY root@$MASTER_IP \
      "kubectl get node $TARGET_HOSTNAME --no-headers 2>/dev/null | awk '{print \$2}'" || true)
    if [[ "$NODE_STATUS" == "Ready" ]]; then
      echo -e "     $TARGET_HOSTNAME joined cluster successfully ✓"
      break
    fi
    if [[ $attempt -eq 24 ]]; then
      echo -e "${RED}Error: Node did not become Ready after 2 minutes.${NC}"
      exit 1
    fi
    echo -e "     Waiting... ($attempt/24)"
    sleep 5
  done
fi

# ─── STEP 3: Scan existing nodes and ports ───────────────────────────────────
echo -e "\n${YELLOW}[3/8] Scanning existing nodes and ports...${NC}"
EXISTING=$(ssh -i $SSH_KEY root@$MASTER_IP \
  "kubectl get svc --all-namespaces | grep zigchain" 2>/dev/null)

LAST_NODE=$(echo "$EXISTING" | grep -oP 'zigchain-node\K[0-9]+' | sort -n | tail -1)
[[ -z "$LAST_NODE" ]] && LAST_NODE=0

ALL_USED_PORTS=$(echo "$EXISTING" | grep -oP '(?<=:)\d{5}(?=/TCP)' | sort -n | uniq)

LAST_RPC=$(echo "$ALL_USED_PORTS"  | grep '^306' | sort -n | tail -1)
LAST_LCD=$(echo "$ALL_USED_PORTS"  | grep '^31[3-9]' | sort -n | tail -1)
LAST_GRPC=$(echo "$ALL_USED_PORTS" | grep '^300' | sort -n | tail -1)

[[ -z "$LAST_RPC" ]]  && LAST_RPC=30650
[[ -z "$LAST_LCD" ]]  && LAST_LCD=31300
[[ -z "$LAST_GRPC" ]] && LAST_GRPC=30089

echo -e "     Last node: $LAST_NODE"
echo -e "     All used NodePorts: $(echo $ALL_USED_PORTS | tr '\n' ' ')"
echo -e "     Last ports — RPC:$LAST_RPC LCD:$LAST_LCD GRPC:$LAST_GRPC"

next_free_port() {
  local port=$((${1} + ${2}))
  while echo "$ALL_USED_PORTS" | grep -qx "${port}"; do
    port=$((port + ${2}))
  done
  echo $port
}

# ─── STEP 4: Plan nodes ──────────────────────────────────────────────────────
echo -e "\n${YELLOW}[4/8] Planning deployment...${NC}"
echo ""

declare -a NODE_NAMES NODE_RPCS NODE_LCDS NODE_P2PS NODE_GRPCS NODE_DIRS

NEXT_RPC=$LAST_RPC
NEXT_LCD=$LAST_LCD
NEXT_GRPC=$LAST_GRPC

for i in $(seq 1 $NODE_COUNT); do
  NODE_NUM=$((LAST_NODE + i))

  NEXT_RPC=$(next_free_port $NEXT_RPC 10)
  NEXT_LCD=$(next_free_port $NEXT_LCD 100)
  NEXT_GRPC=$(next_free_port $NEXT_GRPC 1)

  NEXT_P2P=$((NEXT_RPC + 1))
  while echo "$ALL_USED_PORTS" | grep -qx "${NEXT_P2P}"; do
    NEXT_P2P=$((NEXT_P2P + 1))
  done

  ALL_USED_PORTS="$ALL_USED_PORTS
$NEXT_RPC
$NEXT_LCD
$NEXT_P2P
$NEXT_GRPC"

  NODE_NAMES+=("node${NODE_NUM}")
  NODE_RPCS+=($NEXT_RPC)
  NODE_LCDS+=($NEXT_LCD)
  NODE_P2PS+=($NEXT_P2P)
  NODE_GRPCS+=($NEXT_GRPC)
  NODE_DIRS+=("/root/.zigchain-node${NODE_NUM}")

  echo -e "  - node${NODE_NUM} → RPC:$NEXT_RPC LCD:$NEXT_LCD P2P:$NEXT_P2P GRPC:$NEXT_GRPC DIR:/root/.zigchain-node${NODE_NUM}"
done

echo ""
read -p "Looks good? Deploy now? (yes/no): " CONFIRM
[[ "$CONFIRM" != "yes" ]] && echo -e "${RED}Cancelled.${NC}" && exit 0

# ─── STEP 5: Prepare data directories ────────────────────────────────────────
echo -e "\n${YELLOW}[5/8] Preparing data directories on $TARGET_IP...${NC}"

for i in $(seq 0 $((NODE_COUNT - 1))); do
  DIR=${NODE_DIRS[$i]}
  NAME=${NODE_NAMES[$i]}
  echo -e "     Setting up $DIR..."

  ssh -i $SSH_KEY root@$TARGET_IP "
    set -e
    mkdir -p $DIR/cosmovisor/genesis/bin
    mkdir -p $DIR/cosmovisor/upgrades
    mkdir -p $DIR/data
    mkdir -p $DIR/config
    mkdir -p $DIR/wasm

    cp -f ${COSMOVISOR_SOURCE}/cosmovisor/genesis/bin/zigchaind $DIR/cosmovisor/genesis/bin/zigchaind
    chmod +x $DIR/cosmovisor/genesis/bin/zigchaind
    ln -sfn /zigchain/cosmovisor/genesis $DIR/cosmovisor/current

    cp -f ${COSMOVISOR_SOURCE}/config/genesis.json $DIR/config/genesis.json
    cp -f ${COSMOVISOR_SOURCE}/config/config.toml  $DIR/config/config.toml
    cp -f ${COSMOVISOR_SOURCE}/config/app.toml     $DIR/config/app.toml

    sed -i 's|laddr = \"tcp://127.0.0.1:26657\"|laddr = \"tcp://0.0.0.0:26657\"|' $DIR/config/config.toml
    sed -i 's|minimum-gas-prices = \"\"|minimum-gas-prices = \"0.0025uzig\"|' $DIR/config/app.toml
    echo 'Directory ready'
  " && echo -e "     ${NAME} ✓" || { echo -e "${RED}     ${NAME} FAILED${NC}"; exit 1; }
done

# ─── STEP 6: Deploy to Kubernetes ────────────────────────────────────────────
echo -e "\n${YELLOW}[6/8] Deploying to Kubernetes...${NC}"
ssh -i $SSH_KEY root@$MASTER_IP "kubectl create namespace $NAMESPACE 2>/dev/null || true"

for i in $(seq 0 $((NODE_COUNT - 1))); do
  NAME=${NODE_NAMES[$i]}
  RPC=${NODE_RPCS[$i]}
  LCD=${NODE_LCDS[$i]}
  P2P=${NODE_P2PS[$i]}
  GRPC=${NODE_GRPCS[$i]}
  DIR=${NODE_DIRS[$i]}

  echo -e "     Deploying zigchain-$NAME..."

  ssh -i $SSH_KEY root@$MASTER_IP "cat <<EOF | kubectl apply -f -
apiVersion: apps/v1
kind: Deployment
metadata:
  name: zigchain-$NAME
  namespace: $NAMESPACE
  labels:
    app: zigchain
    node: $NAME
spec:
  replicas: 1
  selector:
    matchLabels:
      app: zigchain
      node: $NAME
  template:
    metadata:
      labels:
        app: zigchain
        node: $NAME
    spec:
      nodeSelector:
        kubernetes.io/hostname: $TARGET_HOSTNAME
      containers:
        - name: zigchain-$NAME
          image: $IMAGE
          imagePullPolicy: Always
          args: [\"run\", \"start\", \"--home\", \"/zigchain\", \"--minimum-gas-prices\", \"0.0025uzig\"]
          env:
            - name: DAEMON_NAME
              value: \"zigchaind\"
            - name: DAEMON_HOME
              value: \"/zigchain\"
            - name: DAEMON_ALLOW_DOWNLOAD_BINARIES
              value: \"true\"
            - name: DAEMON_RESTART_AFTER_UPGRADE
              value: \"true\"
            - name: DAEMON_POLL_INTERVAL
              value: \"300ms\"
            - name: UNSAFE_SKIP_BACKUP
              value: \"false\"
          ports:
            - containerPort: 26657
            - containerPort: 1317
            - containerPort: 26656
            - containerPort: 9090
          resources:
            requests:
              memory: \"2Gi\"
              cpu: \"500m\"
            limits:
              memory: \"4Gi\"
              cpu: \"2000m\"
          volumeMounts:
            - name: zigchain-data
              mountPath: /zigchain
      volumes:
        - name: zigchain-data
          hostPath:
            path: $DIR
            type: DirectoryOrCreate
---
apiVersion: v1
kind: Service
metadata:
  name: zigchain-$NAME-svc
  namespace: $NAMESPACE
spec:
  type: NodePort
  selector:
    app: zigchain
    node: $NAME
  ports:
    - name: rpc
      port: $RPC
      targetPort: 26657
      nodePort: $RPC
    - name: lcd
      port: $LCD
      targetPort: 1317
      nodePort: $LCD
    - name: p2p
      port: $P2P
      targetPort: 26656
      nodePort: $P2P
    - name: grpc
      port: $GRPC
      targetPort: 9090
      nodePort: $GRPC
EOF"
  echo -e "     zigchain-$NAME ✓"
done

# ─── STEP 7: Verify pods ─────────────────────────────────────────────────────
echo -e "\n${YELLOW}[7/8] Verifying pods...${NC}"
sleep 8
ssh -i $SSH_KEY root@$MASTER_IP "kubectl get pods -n $NAMESPACE -o wide"

# ─── STEP 8: Update HAProxy ───────────────────────────────────────────────────
echo -e "\n${YELLOW}[8/8] Updating HAProxy config...${NC}"

for i in $(seq 0 $((NODE_COUNT - 1))); do
  NAME=${NODE_NAMES[$i]}
  RPC=${NODE_RPCS[$i]}
  LCD=${NODE_LCDS[$i]}

  echo -e "     Adding $NAME to HAProxy..."

  ssh -i $SSH_KEY root@$MASTER_IP "
    cp ${HAPROXY_CFG} ${HAPROXY_CFG}.bak

    python3 - << PYEOF
import sys

cfg_path  = '${HAPROXY_CFG}'
node_name = '${NAME}'
master_ip = '${MASTER_IP}'
rpc_port  = '${RPC}'
lcd_port  = '${LCD}'

rpc_line = '    server {} {}:{} check inter 10s fall 3 rise 2\n'.format(node_name, master_ip, rpc_port)
lcd_line = '    server {} {}:{} check inter 10s fall 3 rise 2\n'.format(node_name, master_ip, lcd_port)

with open(cfg_path, 'r') as f:
    lines = f.readlines()

if any('server {} '.format(node_name) in line for line in lines):
    print('{} already in HAProxy, skipping.'.format(node_name))
    sys.exit(0)

new_lines = []
in_rpc = False
in_lcd = False
rpc_done = False
lcd_done = False

for idx, line in enumerate(lines):
    stripped = line.strip()
    if stripped.startswith('backend rpc_backend'):
        in_rpc = True
        in_lcd = False
    elif stripped.startswith('backend lcd_backend'):
        in_lcd = True
        in_rpc = False
    elif stripped.startswith('backend ') or stripped.startswith('frontend ') or stripped.startswith('listen '):
        in_rpc = False
        in_lcd = False

    is_last_server = False
    if (in_rpc or in_lcd) and stripped.startswith('server '):
        next_idx = idx + 1
        while next_idx < len(lines) and lines[next_idx].strip() == '':
            next_idx += 1
        if next_idx >= len(lines) or not lines[next_idx].strip().startswith('server '):
            is_last_server = True

    new_lines.append(line)

    if in_rpc and is_last_server and not rpc_done:
        new_lines.append(rpc_line)
        rpc_done = True
    if in_lcd and is_last_server and not lcd_done:
        new_lines.append(lcd_line)
        lcd_done = True

with open(cfg_path, 'w') as f:
    f.writelines(new_lines)

print('{} added to rpc_backend and lcd_backend'.format(node_name))
PYEOF

    haproxy -c -f ${HAPROXY_CFG} && systemctl reload haproxy && echo 'HAProxy reloaded ✓' || {
      echo 'Config invalid — restoring backup'
      cp ${HAPROXY_CFG}.bak ${HAPROXY_CFG}
    }
  " && echo -e "     $NAME added to HAProxy ✓" || echo -e "${RED}     HAProxy update failed${NC}"
done

echo ""
echo -e "${GREEN}===============================${NC}"
echo -e "${GREEN}  Deployment Complete!${NC}"
echo -e "${GREEN}===============================${NC}"
echo ""
echo -e "RPC endpoints:"
for i in $(seq 0 $((NODE_COUNT - 1))); do
  echo -e "  curl http://$TARGET_IP:${NODE_RPCS[$i]}/status"
done
echo ""
echo -e "HAProxy: https://rpc.zigscan.net"
