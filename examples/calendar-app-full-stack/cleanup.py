#!/usr/bin/env python3
"""Tear down leftover resources of a terraform-openstack-rke2 cluster.

Background: when students run terraform for this example from different
machines / states, terraform can no longer clean up all resources it
created, and the next `terraform apply` fails. This script lists every
resource of the project that belongs to the cluster (names/descriptions
contain the cluster name pattern, default "-k8s", because main.tf sets
`cluster_name = "<project>-k8s"`) and deletes them after explicit
confirmation, in the order required by cross-resource dependencies:

  1. octavia load balancers (cascade)
  2. compute instances (waits until they are gone)
  3. keypairs
  4. server groups
  5. volumes ("pattern" or "pvc-*" from the Cinder CSI driver)
  6. floating IPs (description contains pattern)
  7. octavia ports ("octavia-lb-*") in cluster networks
  8. routers (removes interfaces from cluster subnets first)
  9. networks (removes remaining tenant ports and subnets first)
 10. security groups (name contains pattern, description contains pattern,
     or CCM-created "lb-sg-<service-uid>-*" groups)
 11. object store containers incl. objects (etcd snapshots, restic, velero)
 12. application credentials

Usage:
    python3 cleanup.py                  # list, confirm, delete
    python3 cleanup.py --dry-run        # list only
    python3 cleanup.py --yes            # delete without confirmation prompt
    python3 cleanup.py --pattern other-k8s --cloud othercloud

Requirements: `python3 -m pip install openstacksdk` and working OpenStack
credentials (OS_CLOUD environment variable or a clouds.yaml in the working
directory, as used by the terraform example in this directory).

WARNING: deletion is destructive and cannot be undone. The confirmation
prompt requires typing the cluster name pattern.

NOTE: the script deletes OpenStack resources behind terraform's back, so
the local terraform state afterwards references resources that no longer
exist and the next `terraform apply`/`destroy` fails while refreshing
them. Delete the state files afterwards and start fresh:

    rm terraform.tfstate terraform.tfstate.backup
"""

import argparse
import sys
import time

try:
    import openstack
except ImportError:
    sys.exit("error: openstacksdk is required: python3 -m pip install openstacksdk")

# Ports owned by these services are managed by Neutron itself (removed with
# the subnet) or would fail to delete; they never block network deletion.
SKIP_PORT_OWNERS = ("network:dhcp",)


def matches(value, pattern):
    return bool(value) and pattern in value


def collect_plan(conn, pattern):
    """Build the ordered deletion plan.

    Returns a list of (category, [(display, delete_callable), ...]).
    Resource objects are bound into the callables, so listing and deleting
    are decoupled (a resource that vanished in between is ignored via
    ignore_missing where the API supports it).
    """
    plan = []

    def add(category, items):
        if items:
            plan.append((category, items))

    # 1. Load balancers (created by the cloud controller manager for
    #    type=LoadBalancer services). Cascade deletes listeners, pools,
    #    members, health monitors and the VIP port.
    try:
        lbs = [lb for lb in conn.load_balancer.load_balancers()
               if matches(lb.name, pattern)]
        add("Load balancers (octavia, cascade)", [
            (f"{lb.name}  [{lb.provisioning_status}]", lb)
            for lb in lbs
        ])
    except Exception as e:
        print(f"warning: could not list load balancers: {e}", file=sys.stderr)

    # 2. Instances
    servers = [s for s in conn.compute.servers() if matches(s.name, pattern)]
    add("Instances", [
        (f"{s.name}  [{s.status}]", s) for s in servers
    ])

    # 3. Keypairs
    keypairs = [k for k in conn.compute.keypairs() if matches(k.name, pattern)]
    add("Keypairs", [
        (k.name, k) for k in keypairs
    ])

    # 4. Server groups
    groups = [g for g in conn.compute.server_groups()
              if matches(g.name, pattern)]
    add("Server groups", [
        (g.name, g) for g in groups
    ])

    # 5. Volumes: cluster-named volumes and PVCs of the Cinder CSI driver
    volumes = [v for v in conn.block_storage.volumes()
               if matches(v.name, pattern)
               or (v.name and v.name.startswith("pvc-"))]
    add("Volumes (cluster-named or pvc-*)", [
        (f"{v.name or v.id}  [{v.status}]", v) for v in volumes
    ])

    # 6. Floating IPs, e.g. "FIP for cloudserv17-k8s-vip (used)" or
    #    "Floating IP for Kubernetes external service <ns>/<name> ...
    #    from cluster cloudserv17-k8s"
    fips = [f for f in conn.network.ips()
            if matches(f.description, pattern)]
    add("Floating IPs (description contains pattern)", [
        (f"{f.floating_ip_address}  ({(f.description or '')[:60]})", f)
        for f in fips
    ])

    # 7. Octavia ports (VIP/VRRP/member leftovers) in cluster networks
    octavia_ports = []
    networks = [n for n in conn.network.networks()
                if matches(n.name, pattern)]
    for net in networks:
        for port in conn.network.ports(network_id=net.id):
            if (port.name or "").startswith("octavia-lb-"):
                octavia_ports.append(port)
    add("Octavia LB ports (octavia-lb-*) in cluster networks", [
        (f"{p.name}  [{p.device_owner}]", p) for p in octavia_ports
    ])

    # 8. Routers (cluster router incl. the interfaces to cluster subnets)
    routers = [r for r in conn.network.routers() if matches(r.name, pattern)]
    add("Routers", [
        (r.name, r) for r in routers
    ])

    # 9. Networks incl. subnets and remaining tenant ports
    add("Networks (subnets and remaining ports are removed first)", [
        (n.name, n) for n in networks
    ])

    # 10. Security groups: terraform groups (name contains pattern), CCM
    #     service groups (description contains pattern) and leaked
    #     lb-sg-<service-uid>-* groups (empty description)
    sgs = [sg for sg in conn.network.security_groups()
           if matches(sg.name, pattern)
           or matches(sg.description, pattern)
           or (sg.name or "").startswith("lb-sg-")]
    add("Security groups", [
        (f"{sg.name}  ({(sg.description or '')[:50]})", sg) for sg in sgs
    ])

    # 11. Object store containers incl. objects (etcd snapshots, restic, velero)
    try:
        containers = [c for c in conn.object_store.containers()
                      if matches(c.name, pattern)]
        add("Object store containers (incl. objects)", [
            (c.name, c) for c in containers
        ])
    except Exception as e:
        print(f"warning: could not list object store containers: {e}",
              file=sys.stderr)

    # 12. Application credentials (e.g. "<cluster>-credentials").
    #     WARNING: if you authenticated with the application credential that
    #     is about to be deleted, your own session may become invalid.
    try:
        user_id = conn.session.get_user_id()
        appcreds = [c for c in conn.identity.application_credentials(user=user_id)
                    if matches(c.name, pattern)]
        add("Application credentials", [
            (c.name, (user_id, c)) for c in appcreds
        ])
    except Exception as e:
        print(f"warning: could not list application credentials: {e}",
              file=sys.stderr)

    return plan


def execute_plan(conn, plan, wait_timeout):
    """Run the plan in order, best effort; returns a list of failures."""
    failures = []

    def attempt(category, display, fn):
        try:
            fn()
            print(f"  deleted {display}")
        except Exception as e:
            message = getattr(e, "message", None) or str(e)
            failures.append((category, display, message))
            print(f"  FAILED  {display}: {message}", file=sys.stderr)

    for category, items in plan:
        print(f"\n{category}:")
        if category.startswith("Instances"):
            for _, server in items:
                attempt(category, server.name,
                        lambda s=server: conn.compute.delete_server(
                            s.id, ignore_missing=True))
            # Wait until the instances (and their ports/attachments) are
            # really gone, otherwise server groups and volume deletion run
            # into 409 conflicts.
            for _, server in items:
                try:
                    conn.compute.wait_for_delete(server, timeout=wait_timeout)
                except Exception as e:
                    print(f"  warning: {server.name} not confirmed deleted "
                          f"within {wait_timeout}s: {e}", file=sys.stderr)
        elif category.startswith("Routers"):
            for _, router in items:
                for net in conn.network.networks():
                    for subnet in conn.network.subnets(network_id=net.id):
                        try:
                            conn.network.remove_interface_from_router(
                                router, subnet_id=subnet.id)
                        except Exception:
                            pass
                attempt(category, router.name,
                        lambda r=router: conn.network.delete_router(
                            r, ignore_missing=True))
        elif category.startswith("Networks"):
            for _, net in items:
                for port in conn.network.ports(network_id=net.id):
                    owner = port.device_owner or ""
                    if any(owner.startswith(o) for o in SKIP_PORT_OWNERS):
                        continue
                    attempt(category, f"port {port.name or port.id}",
                            lambda p=port: conn.network.delete_port(
                                p, ignore_missing=True))
                for subnet in conn.network.subnets(network_id=net.id):
                    attempt(category, f"subnet {subnet.name}",
                            lambda s=subnet: conn.network.delete_subnet(
                                s, ignore_missing=True))
                attempt(category, f"network {net.name}",
                        lambda n=net: conn.network.delete_network(
                            n, ignore_missing=True))
        elif category.startswith("Object store"):
            for _, container in items:
                try:
                    for obj in conn.object_store.objects(container=container):
                        attempt(category, f"object {container.name}/{obj.name}",
                                lambda o=obj, c=container:
                                conn.object_store.delete_object(o, container=c))
                    attempt(category, f"container {container.name}",
                            lambda c=container: conn.object_store.delete_container(
                                c, ignore_missing=True))
                except Exception as e:
                    failures.append((category, container.name, str(e)))
                    print(f"  FAILED  {container.name}: {e}", file=sys.stderr)
        elif category.startswith("Application credentials"):
            for _, (user_id, cred) in items:
                attempt(category, cred.name,
                        lambda u=user_id, c=cred:
                        conn.identity.delete_application_credential(
                            u, c, ignore_missing=True))
        elif category.startswith("Load balancers"):
            for _, lb in items:
                attempt(category, lb.name,
                        lambda l=lb: conn.load_balancer.delete_load_balancer(
                            l, cascade=True, ignore_missing=True))
                try:
                    conn.load_balancer.wait_for_delete(lb, timeout=wait_timeout)
                except Exception as e:
                    print(f"  warning: load balancer {lb.name} not confirmed "
                          f"deleted within {wait_timeout}s: {e}",
                          file=sys.stderr)
        elif category.startswith("Volumes"):
            for _, volume in items:
                # No force=True: the force-delete extension needs the admin
                # policy volume:force_delete and fails with 403 for normal
                # users (403: "Policy doesn't allow volume:force_delete").
                attempt(category, volume.name or volume.id,
                        lambda v=volume: conn.block_storage.delete_volume(
                            v, ignore_missing=True))
        else:
            for _, resource in items:
                display = getattr(resource, "name", None) or resource.id
                if category.startswith("Keypairs"):
                    attempt(category, display,
                            lambda k=resource: conn.compute.delete_keypair(k))
                elif category.startswith("Server groups"):
                    attempt(category, display,
                            lambda g=resource: conn.compute.delete_server_group(g))
                elif category.startswith("Floating IPs"):
                    attempt(category, display,
                            lambda f=resource: conn.network.delete_ip(
                                f, ignore_missing=True))
                elif category.startswith("Octavia LB ports"):
                    attempt(category, display,
                            lambda p=resource: conn.network.delete_port(
                                p, ignore_missing=True))
                elif category.startswith("Security groups"):
                    attempt(category, display,
                            lambda s=resource: conn.network.delete_security_group(
                                s, ignore_missing=True))
                else:
                    failures.append((category, display, "no delete handler"))

    return failures


def main():
    parser = argparse.ArgumentParser(
        description="List and delete leftover terraform-openstack-rke2 "
                    "cluster resources (see --pattern).")
    parser.add_argument("--pattern", default="-k8s",
                        help="cluster name pattern (default: -k8s, from "
                             "main.tf cluster_name = '<project>-k8s')")
    parser.add_argument("--cloud", default=None,
                        help="cloud name from clouds.yaml "
                             "(default: OS_CLOUD or 'openstack')")
    parser.add_argument("--dry-run", action="store_true",
                        help="only list matching resources, delete nothing")
    parser.add_argument("--yes", action="store_true",
                        help="skip the confirmation prompt")
    parser.add_argument("--wait-timeout", type=int, default=600,
                        help="seconds to wait for async deletions "
                             "(default: 600)")
    args = parser.parse_args()

    cloud = args.cloud or __import__("os").environ.get("OS_CLOUD", "openstack")
    conn = openstack.connect(cloud=cloud)
    project = conn.current_project.name if conn.current_project else "?"
    print(f"cloud: {cloud}  project: {project}  pattern: {args.pattern!r}\n")

    plan = collect_plan(conn, args.pattern)

    if not plan:
        print("No matching resources found, nothing to do.")
        return

    total = 0
    for category, items in plan:
        print(f"{category}: {len(items)}")
        for display, _ in items:
            print(f"  - {display}")
        total += len(items)

    print(f"\nTotal: {total} resource(s)")

    if args.dry_run:
        print("dry run: nothing deleted")
        return

    if not args.yes:
        try:
            answer = input(f"\nType '{args.pattern}' to delete all listed "
                           "resources (anything else aborts): ")
        except EOFError:
            answer = ""
        if answer.strip() != args.pattern:
            print("aborted, nothing deleted")
            return

    failures = execute_plan(conn, plan, args.wait_timeout)

    print(f"\nCleanup finished, {total - len(failures)}/{total} deleted.")
    if failures:
        print("Failed (resources may have vanished meanwhile or were still "
              "in use; re-run the script to retry):")
        for category, display, message in failures:
            print(f"  [{category}] {display}: {message}")
        sys.exit(1)


if __name__ == "__main__":
    main()
