# One-Key Deploy Slurm

Automated Slurm workload manager deployment scripts for single-node clusters.

## CentOS 8

### Prerequisites
- CentOS 8 system
- Root privileges

### Usage

```bash
cd centos8
sudo bash install_slurm.sh
```

### Features
- Auto-detects CPU, memory, and GPU hardware
- Configures Munge authentication
- Supports NVIDIA GPU scheduling
- Creates single-node cluster ready for job submission

### Configuration
Edit `slurm.env` to customize cluster name and paths before installation.
