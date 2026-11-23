#!/usr/bin/env bash
# Remove orphaned Octavia load balancer ports from a Neutron subnet.
#
# Why this exists
# ---------------
# Kubernetes Services of type LoadBalancer create an Octavia load balancer
# with a VIP port in the cluster subnet (see the CCM cloud-controller
# configuration in this module: lb subnet = agents subnet). Two upstream
# bugs leak resources into the subnet when a load balancer creation fails:
#
# 1. Octavia (server side) intermittently fails load balancer creation with
#    HTTP 500 `{"faultstring": "None does not appear to be an IPv4 or IPv6
#    address"}` AFTER the VIP port has already been allocated. The taskflow
#    revert removes the load balancer record, but not the port, leaking a
#    port named `octavia-lb-<lb-id>` with an empty device_owner. Observed on
#    2026-11-19 (kolla-ansible based lab cloud): four failed creation
#    attempts, four leaked ports, timestamps matching the CCM retry log
#    one-to-one. Exact failing task/stack trace is only visible in the
#    octavia-worker logs on the cloud side. Until fixed and deployed there,
#    every CCM creation retry leaks one port.
#
# 2. cloud-provider-openstack (CCM) leaks the per-service security group
#    `lb-sg-<service-uid>-*` in the same failed-creation path, see upstream
#    issue https://github.com/kubernetes/cloud-provider-openstack/issues/3279
#    (with `manage-security-groups = true`, as configured in this module).
#    Security groups do not block subnet deletion, so this script
#    intentionally leaves them alone.
#
# The leaked ports keep `terraform destroy` from deleting the subnet
# (Neutron refuses: subnet still has ports attached). This script deletes
# ONLY ports that satisfy ALL of the following:
#
#   - a fixed IP in the given subnet
#   - device_owner is empty, or "neutron:LOADBALANCERV2"
#     (leaked VIP ports have no owner; the legacy Neutron LBaaS v2 plugin
#     uses "neutron:LOADBALANCERV2" -- both owners are never used by
#     compute instances, routers or amphorae)
#   - the load balancer referenced by the port (name suffix for VIP ports,
#     device_id for LBaaS v2 ports) no longer exists (HTTP 404 in Octavia)
#
# Everything else is left untouched, so active load balancers keep working.
# Ports of amphora pool members (device_owner "octavia") are out of scope:
# they are cleaned up by Octavia itself on load balancer deletion.
#
# Requirements at terraform destroy time: openstack CLI
# (python-openstackclient), curl, jq, and working OpenStack credentials
# (OS_CLOUD environment variable or a clouds.yaml in the working directory,
# as used by the examples in this repository). If authentication is not
# available the script fails with a clear error, so that a blocked destroy
# is not silently ignored.

set -euo pipefail

usage() { echo "usage: $0 [--dry-run] <subnet-id>" >&2; exit 2; }

DRY_RUN=0
if [[ "${1:-}" == "--dry-run" ]]; then
  DRY_RUN=1
  shift
fi
[[ $# -eq 1 ]] || usage
subnet_id=$1

for tool in openstack curl jq; do
  if ! command -v "$tool" >/dev/null; then
    echo "error: '$tool' is required to clean up orphaned octavia ports before subnet deletion" >&2
    exit 1
  fi
done

export OS_CLOUD="${OS_CLOUD:-openstack}"

token=$(openstack token issue -f value -c id)
endpoint=$(openstack catalog show load-balancer -f json |
  jq -r '[.endpoints[]? | select(.interface == "public") | .url] | first // empty')
if [[ -z "$endpoint" ]]; then
  echo "error: could not resolve the public octavia (load-balancer) endpoint from the service catalog" >&2
  exit 1
fi
endpoint="${endpoint%/}"

lb_exists() {
  local lb_id=$1 code
  code=$(curl -s -o /dev/null -w '%{http_code}' \
    -H "X-Auth-Token: $token" "$endpoint/v2.0/lbaas/loadbalancers/$lb_id")
  [[ "$code" == "200" ]]
}

# Candidate ports: fixed IP in the subnet, no compute/router/amphora owner,
# and the owning load balancer can be determined unambiguously.
candidates=$(openstack port list --fixed-ip subnet="$subnet_id" -f json | jq -r '
  .[]
  | ((."Device Owner") // "") as $owner
  | ((."Device ID") // "") as $device_id
  | ((."Name") // "") as $name
  | select($owner == "" and $device_id == "" and
      ($name | test("^octavia-lb-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"))) |
    [.ID, $name, ($name | sub("^octavia-lb-"; ""))]
  | @tsv
')
# additionally: leaked Neutron LBaaS v2 VIP ports (owner names the plugin,
# device_id is the load balancer id)
candidates+=$'\n'$(openstack port list --fixed-ip subnet="$subnet_id" -f json | jq -r '
  .[]
  | select((."Device Owner") // "" == "neutron:LOADBALANCERV2")
  | select((."Device ID") // "" != "")
  | [."ID", (."Name" // "-"), ."Device ID"]
  | @tsv
')

deleted=0
while IFS=$'\t' read -r port_id port_name lb_id; do
  [[ -n "$port_id" ]] || continue
  if lb_exists "$lb_id"; then
    echo "keeping port $port_id ($port_name): load balancer $lb_id still exists"
  elif [[ "$DRY_RUN" == 1 ]]; then
    echo "dry-run: would delete orphaned port $port_id ($port_name), load balancer $lb_id no longer exists"
    deleted=$((deleted + 1))
  else
    echo "deleting orphaned port $port_id ($port_name), load balancer $lb_id no longer exists"
    openstack port delete "$port_id"
    deleted=$((deleted + 1))
  fi
done <<< "$candidates"

echo "octavia port cleanup finished: $deleted orphaned port(s) removed"
