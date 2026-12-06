# Defguard, the VPN that runs next to NetBird (services/defguard, services/defguard-edge).
# It is split by exposure: core, the management app, stays private on the main VM, and
# only its two public parts run here on the NetBird VM: the edge (enrollment, behind
# this VM's Caddy) and the gateway (WireGuard on UDP 443, which the web NSG already
# allows). Core connects out to both over gRPC, so those ports open only to the main VM.
resource "oci_core_network_security_group" "defguard" {
  compartment_id = local.compartment_id
  vcn_id         = oci_core_vcn.main.id
  display_name   = "defguard-nsg"
  freeform_tags  = local.common_tags
}

resource "oci_core_network_security_group_security_rule" "defguard" {
  # Unlike the web rules, each port here has its own allowed source.
  for_each = {
    "Defguard edge gRPC (from core)"       = { port = 50051, source = "${oci_core_instance.arm_vm.private_ip}/32" }
    "Defguard gateway gRPC (from core)"    = { port = 50066, source = "${oci_core_instance.arm_vm.private_ip}/32" }
    "Defguard gateway health (from Gatus)" = { port = 50067, source = "${oci_core_instance.watchtower.private_ip}/32" }
  }

  network_security_group_id = oci_core_network_security_group.defguard.id
  direction                 = "INGRESS"
  protocol                  = "6" # TCP
  source                    = each.value.source
  source_type               = "CIDR_BLOCK"
  description               = each.key

  tcp_options {
    destination_port_range {
      min = each.value.port
      max = each.value.port
    }
  }
}
