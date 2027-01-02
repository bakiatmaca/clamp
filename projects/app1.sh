# Project settings. The file name is the project name. Values only, no secrets.
# shellcheck shell=bash disable=SC2034

MAIN_REPO="$HOME/pool/workspace/app1"                # your trusted repository
SSH_PORT=2256                                        # unique per project
SUBNET_PREFIX="10.89.77"                             # unique per project, used as a /24

# Extra hosts for this project, for example:
#   (registry.npmjs.org)               npm (also accepts publishing: a leak path)
#   (pypi.org files.pythonhosted.org)  pip
EXTRA_DOMAINS=()

# Any value from config.sh marked "run" can be overridden here, for example:
# VM_RAM_MIB=4096
# ALLOW_PORT_FORWARDING="yes"
# OUTER_BRIDGE_ENABLED="yes"
# OUTER_BRIDGE_TARGET_IP="192.168.122.50"
