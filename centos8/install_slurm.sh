#!/bin/bash
set -e # Exit immediately if a command exits with a non-zero status

# Load environment variables
if [ -f ./slurm.env ]; then
    source ./slurm.env
else
    echo "Error: Configuration file 'slurm.env' not found."
    exit 1
fi

# Color definitions for output
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
RED='\033[0;31m'
NC='\033[0m' # No Color

log() {
    echo -e "${GREEN}[Slurm-Installer] $1${NC}"
}

warn() {
    echo -e "${YELLOW}[WARNING] $1${NC}"
}

error() {
    echo -e "${RED}[ERROR] $1${NC}"
    exit 1
}

# Check for Root privileges
if [ "$EUID" -ne 0 ]; then
  error "Please run this script as root or with sudo."
fi

# Detect Hostname
HOSTNAME=$(hostname)
log "Detected Hostname: $HOSTNAME"

# ==========================================
# 1. System Preparation & Dependencies
# ==========================================
log "Step 1/6: Configuring repositories and installing dependencies..."

# Install EPEL repository
dnf install epel-release -y

# Enable PowerTools (Required for Slurm dependencies on CentOS 8)
# Try both casing styles as repo names can vary slightly
dnf config-manager --set-enabled powertools || dnf config-manager --set-enabled PowerTools || true
dnf makecache

log "Installing Munge and Slurm..."
dnf install munge munge-libs munge-devel -y
dnf install slurm slurm-slurmd slurm-slurmctld -y

# ==========================================
# 2. User & Munge Configuration
# ==========================================
log "Step 2/6: Configuring Users and Authentication..."

# Create Slurm user if it doesn't exist
if ! id "$SLURM_USER" &>/dev/null; then
    log "Creating system user: $SLURM_USER"
    groupadd -r $SLURM_USER
    useradd -r -g $SLURM_USER -d $SPOOL_DIR -s /sbin/nologin $SLURM_USER
fi

# Generate Munge Key if missing
if [ ! -f /etc/munge/munge.key ]; then
    log "Generating Munge Key..."
    create-munge-key
fi

# Set strict permissions for Munge (Critical)
chown munge:munge /etc/munge/munge.key
chmod 400 /etc/munge/munge.key
systemctl enable --now munge

# Verify Munge authentication
if munge -n | unmunge | grep -q "Success"; then
    log "Munge authentication check PASSED."
else
    error "Munge authentication FAILED. Please check logs."
fi

# ==========================================
# 3. Directories & Permissions
# ==========================================
log "Step 3/6: Creating directories and fixing permissions..."
mkdir -p $LOG_DIR $RUN_DIR $SPOOL_DIR/ctld $SPOOL_DIR/d

# Ensure Slurm user owns these directories
chown -R $SLURM_USER:$SLURM_USER $LOG_DIR $RUN_DIR $SPOOL_DIR
chmod 755 $RUN_DIR

# ==========================================
# 4. Dynamic Hardware & GPU Detection
# ==========================================
log "Step 4/6: Detecting Hardware Configuration..."

# 4.1 Detect CPU & Memory specs using slurmd -C
# We strip the "NodeName=..." part to get raw specs like "CPUs=X RealMemory=Y..."
RAW_SPECS=$(slurmd -C | head -n 1)
if [ -z "$RAW_SPECS" ]; then
    error "Failed to retrieve hardware specs. Is Slurm installed correctly?"
fi
HW_SPECS=$(echo $RAW_SPECS | awk '{$1=""; print $0}' | sed 's/^[ \t]*//')
log "Detected CPU/RAM Specs: $HW_SPECS"

# 4.2 Detect NVIDIA GPUs
log "Scanning for GPU devices..."
# Count files matching /dev/nvidia[0-9]*
GPU_COUNT=$(ls -1 /dev/nvidia[0-9]* 2>/dev/null | wc -l)

if [ "$GPU_COUNT" -gt 0 ]; then
    log "Detected $GPU_COUNT GPU(s)."
    
    # Construct 'slurm.conf' Gres string (e.g., Gres=gpu:4)
    SLURM_GRES_STR="Gres=gpu:${GPU_COUNT}"
    
    # Construct 'gres.conf' File string
    # Slurm supports range syntax for multiple devices: File=/dev/nvidia[0-3]
    if [ "$GPU_COUNT" -eq 1 ]; then
        GRES_FILE_STR="/dev/nvidia0"
    else
        LAST_INDEX=$((GPU_COUNT - 1))
        GRES_FILE_STR="/dev/nvidia[0-${LAST_INDEX}]"
    fi
    
    CONF_GRES_LINE="NodeName=${HOSTNAME} Name=gpu File=${GRES_FILE_STR}"
else
    warn "No /dev/nvidia* devices found. Configuring for CPU-only mode."
    SLURM_GRES_STR=""
    CONF_GRES_LINE=""
fi

# ==========================================
# 5. Generating Configuration Files
# ==========================================
log "Step 5/6: Generating Slurm configurations..."

# --- slurm.conf ---
cat <<EOF > /etc/slurm/slurm.conf
# Automatically generated slurm.conf
ClusterName=${CLUSTER_NAME}
ControlMachine=${HOSTNAME}
ControlAddr=127.0.0.1
SlurmUser=${SLURM_USER}
AuthType=auth/munge
CryptoType=crypto/munge

StateSaveLocation=${SPOOL_DIR}/ctld
SlurmdSpoolDir=${SPOOL_DIR}/d
SlurmctldPidFile=${RUN_DIR}/slurmctld.pid
SlurmdPidFile=${RUN_DIR}/slurmd.pid
SlurmctldLogFile=${LOG_DIR}/slurmctld.log
SlurmdLogFile=${LOG_DIR}/slurmd.log

# Logging Level
SlurmctldDebug=3
SlurmdDebug=3

# Resource Scheduling (Enabled for Consumable Resources / GPUs)
SelectType=select/cons_tres
SelectTypeParameters=CR_Core_Memory
GresTypes=gpu

# Process Tracking (Cgroup)
ProctrackType=proctrack/cgroup
TaskPlugin=task/cgroup

# Misc
ReturnToService=1
MpiDefault=none
SlurmctldTimeout=120
SlurmdTimeout=300

# Node Definition (Hostname + Specs + GPUs)
NodeName=${HOSTNAME} ${HW_SPECS} State=UNKNOWN ${SLURM_GRES_STR}

# Partition Definition
PartitionName=main Nodes=${HOSTNAME} Default=YES MaxTime=INFINITE State=UP
EOF

# --- gres.conf ---
# Only write configuration if GPUs were detected
cat <<EOF > /etc/slurm/gres.conf
${CONF_GRES_LINE}
EOF

# --- cgroup.conf ---
cat <<EOF > /etc/slurm/cgroup.conf
CgroupMountpoint=/sys/fs/cgroup
CgroupAutomount=yes
ConstrainCores=yes
ConstrainDevices=yes
ConstrainRAMSpace=yes
AllowedSwapSpace=0
EOF

# ==========================================
# 6. Service Start & Verification
# ==========================================
log "Step 6/6: Starting Services..."

systemctl enable slurmctld slurmd
systemctl restart slurmctld
systemctl restart slurmd

# Wait a moment for the node to register with the controller
sleep 3

log "Checking Cluster State (sinfo)..."
sinfo

if [ "$GPU_COUNT" -gt 0 ]; then
    log "Verifying GPU Registration (scontrol)..."
    if scontrol show node $HOSTNAME | grep -q "Gres=gpu:${GPU_COUNT}"; then
        echo -e "${GREEN}SUCCESS: Slurm successfully recognized ${GPU_COUNT} GPU(s)!${NC}"
        echo -e "${GREEN}Deployment Complete. Your single-node cluster is ready.${NC}"
    else
        echo -e "${RED}ERROR: Service started, but GPU configuration was not found in node details.${NC}"
        echo -e "${RED}Please check 'scontrol show node ${HOSTNAME}' manually.${NC}"
    fi
else
    echo -e "${GREEN}Deployment Complete (CPU Only).${NC}"
fi