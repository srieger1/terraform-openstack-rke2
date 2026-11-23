resource "openstack_networking_network_v2" "net" {
  name                  = "${var.name}-net"
  port_security_enabled = "true"
}

resource "openstack_networking_subnet_v2" "servers" {
  name            = "${var.name}-servers-subnet"
  network_id      = openstack_networking_network_v2.net.id
  cidr            = var.subnet_servers_cidr
  ip_version      = 4
  dns_nameservers = var.dns_nameservers4
}

resource "openstack_networking_subnet_v2" "agents" {
  name            = "${var.name}-agents-subnet"
  network_id      = openstack_networking_network_v2.net.id
  cidr            = var.subnet_agents_cidr
  ip_version      = 4
  dns_nameservers = var.dns_nameservers4
}

# Upstream bugs in Octavia and the OpenStack cloud controller manager leak
# orphaned load balancer ports into the agents subnet when a Kubernetes
# LoadBalancer Service is created while Octavia fails intermittently (see
# scripts/cleanup-orphan-octavia-ports.sh for details). The leaked ports
# block deletion of the subnet during terraform destroy. This guard is
# destroyed before the subnet (dependents go first, after all attached
# instances, ports and router interfaces are already gone) and removes only
# provably orphaned octavia ports (empty device owner, referenced load
# balancer gone). It needs the openstack CLI and valid credentials
# (OS_CLOUD or clouds.yaml in the terraform working directory) on the host
# running terraform destroy.
resource "terraform_data" "octavia_port_cleanup" {
  count = var.ff_cleanup_orphan_lb_ports ? 1 : 0

  # captured at create time, so the destroy-time provisioner below does not
  # need to reference another resource (not allowed there)
  triggers_replace = [openstack_networking_subnet_v2.agents.id]

  provisioner "local-exec" {
    when        = destroy
    interpreter = ["/usr/bin/env", "bash", "-c"]
    command     = "${path.module}/scripts/cleanup-orphan-octavia-ports.sh ${self.triggers_replace[0]}"
  }
}

resource "openstack_networking_subnet_v2" "lb" {
  count           = var.ff_lb_subnets_compat ? 1 : 0
  name            = "${var.name}-lb-subnet"
  network_id      = openstack_networking_network_v2.net.id
  cidr            = var.subnet_lb_cidr
  ip_version      = 4
  dns_nameservers = var.dns_nameservers4
}

data "openstack_networking_network_v2" "floating_net" {
  name = var.floating_pool
}

resource "openstack_networking_router_v2" "router" {
  name                = "${var.name}-router"
  external_network_id = data.openstack_networking_network_v2.floating_net.id
}

resource "openstack_networking_router_interface_v2" "servers" {
  router_id = openstack_networking_router_v2.router.id
  subnet_id = openstack_networking_subnet_v2.servers.id
}

resource "openstack_networking_router_interface_v2" "agents" {
  router_id = openstack_networking_router_v2.router.id
  subnet_id = openstack_networking_subnet_v2.agents.id
}

resource "openstack_networking_router_interface_v2" "lb" {
  count     = var.ff_lb_subnets_compat ? 1 : 0
  router_id = openstack_networking_router_v2.router.id
  subnet_id = openstack_networking_subnet_v2.lb[0].id
}

resource "openstack_networking_floatingip_v2" "floating_ip" {
  pool        = var.floating_pool
  description = "FIP for ${var.name}-vip (used)"
}

resource "openstack_networking_floatingip_associate_v2" "fip" {
  floating_ip = openstack_networking_floatingip_v2.floating_ip.address
  port_id     = openstack_networking_port_v2.dummy.id
  # association needs the servers subnet to be reachable from the external
  # network via the router, otherwise Neutron rejects it with
  # ExternalGatewayForFloatingIPNotFound on the first apply
  depends_on = [openstack_networking_router_interface_v2.servers]
}

resource "openstack_networking_port_v2" "dummy" {
  # this port enables the fip to be associated dynamically via allowed_address_pairs
  # if associated directly to a server, it will steal the ip without being ready
  name               = "${var.name}-vip"
  network_id         = openstack_networking_network_v2.net.id
  security_group_ids = [openstack_networking_secgroup_v2.server.id]
  admin_state_up     = false

  fixed_ip {
    subnet_id  = openstack_networking_subnet_v2.servers.id
    ip_address = local.internal_vip
  }
}

moved {
  from = openstack_networking_subnet_v2.lb
  to   = openstack_networking_subnet_v2.lb[0]
}

moved {
  from = openstack_networking_router_interface_v2.lb
  to   = openstack_networking_router_interface_v2.lb[0]
}
