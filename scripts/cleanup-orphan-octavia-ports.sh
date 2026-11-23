#!/usr/bin/env bash
# Remove orphaned Octavia load balancer VIP ports from a Neutron subnet.
#
# Why this exists
# ---------------
# Kubernetes Services of type LoadBalancer create an Octavia load balancer
# with a VIP port in the cluster subnet (the cloud-controller-manager
# configuration in this module uses the agents subnet). The Octavia API
# allocates the VIP port synchronously in the API process
# (AmphoraProviderDriver.create_vip_port -> network driver allocate_vip).
# When the load balancer creation subsequently fails, the API returns 500
# and the already allocated VIP port is leaked: the worker-side flow (whose
# AllocateVIP task would deallocate the port on revert) never starts, and
# the API path has no cleanup of its own.
#
# Observed on 2026-11-19: four failed creation attempts
# (HTTP 500, faultstring "None does not appear to be an IPv4 or IPv6
# address", i.e. an unhandled ipaddress.ip_address(None) somewhere after
# the port was created), four leaked ports, port creation timestamps
# matching the CCM retry log one-to-one. Each leaked port:
#
#   name:        octavia-lb-<lb-id>          (the load balancer no longer
#                exists, so <lb-id> resolves to 404 in Octavia)
#   device_owner Octavia
#   device_id    lb-<lb-id>
#
# Every failed creation retry of the cloud controller manager leaks one
# such port. The leaked ports block `terraform destroy` from deleting the
# subnet (Neutron refuses while ports are attached).
#
# Related upstream leaks, intentionally NOT handled here:
#   - CCM leaks the per-service security group lb-sg-<service-uid>-* in the
#     same failure path, see
#     https://github.com/kubernetes/cloud-provider-openstack/issues/3279
#     (security groups do not block subnet deletion).
#   - Amphora pool member / VRRP ports (device_owner "Octavia", but named
#     octavia-lb-member-* / octavia-lb-vrrp-*) are cleaned up by Octavia
#     itself on load balancer deletion.
#
# This script deletes ONLY ports that satisfy ALL of the following:
#   - a fixed IP in the given subnet
#   - device_owner is "Octavia" or "neutron:LOADBALANCERV2" (the two port
#     styles of Octavia VIPs; compute instances, routers and amphora member
#     ports never use these combinations)
#   - the name/device_id pattern of a VIP port and the embedded load
#     balancer id match
#   - the referenced load balancer no longer exists (HTTP 404 in Octavia)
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

lb_status() {
  # HTTP status of the load balancer lookup; anything but an explicit 200
  # (LB exists) or 404 (LB gone) is treated as "unknown" and never deleted
  curl -s -o /dev/null -w '%{http_code}' \
    -H "X-Auth-Token: $token" "$endpoint/v2.0/lbaas/loadbalancers/$1"
}

uuid_rx='[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'

# Verify identity via `port show`: the list output does not include
# device_owner/device_id, and only a consistent name/device_id pair makes
# a port a provably orphaned VIP port.
port_identity() {
  openstack port show "$1" -f json |
    jq -r '[.device_owner // "", .device_id // ""] | @tsv'
}

deleted=0

# Octavia VIP ports: name octavia-lb-<lb-id>, device_id lb-<lb-id>
while IFS=$'\t' read -r port_id port_name; do
  [[ -n "$port_id" ]] || continue
  lb_id=${port_name#octavia-lb-}
  read -r owner device_id <<< "$(port_identity "$port_id")"
  code=$(lb_status "$lb_id")
  if [[ "$owner" == "Octavia" && "$device_id" == "lb-$lb_id" && "$code" == "404" ]]; then
    if [[ "$DRY_RUN" == 1 ]]; then
      echo "dry-run: would delete orphaned port $port_id ($port_name), load balancer $lb_id no longer exists"
    else
      echo "deleting orphaned port $port_id ($port_name), load balancer $lb_id no longer exists"
      openstack port delete "$port_id"
    fi
    deleted=$((deleted + 1))
  else
    echo "keeping port $port_id ($port_name): owner=$owner device_id=$device_id lb_http=$code"
  fi
done < <(openstack port list --device-owner Octavia --fixed-ip subnet="$subnet_id" -f json |
  jq -r --arg rx "^octavia-lb-$uuid_rx\$" '
    .[] | select((."Name" // "") | test($rx)) | [."ID", ."Name"] | @tsv')

# Legacy Neutron LBaaS v2 VIP ports: device_id is the load balancer id
while IFS=$'\t' read -r port_id; do
  [[ -n "$port_id" ]] || continue
  read -r owner device_id <<< "$(port_identity "$port_id")"
  lb_id=$device_id
  code=$(lb_status "$lb_id")
  if [[ "$owner" == "neutron:LOADBALANCERV2" && "$lb_id" =~ ^$uuid_rx$ && "$code" == "404" ]]; then
    if [[ "$DRY_RUN" == 1 ]]; then
      echo "dry-run: would delete orphaned port $port_id, load balancer $lb_id no longer exists"
    else
      echo "deleting orphaned port $port_id, load balancer $lb_id no longer exists"
      openstack port delete "$port_id"
    fi
    deleted=$((deleted + 1))
  else
    echo "keeping port $port_id: owner=$owner lb_http=$code"
  fi
done < <(openstack port list --device-owner neutron:LOADBALANCERV2 --fixed-ip subnet="$subnet_id" -f json |
  jq -r '.[] | [."ID"] | @tsv')

echo "octavia port cleanup finished: $deleted orphaned port(s) removed"
