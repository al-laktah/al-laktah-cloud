# A small, separate VM that watches the main one: Gatus checks the sites, and an
# independent job verifies the backups (services/watchtower). It runs on the
# Always Free AMD micro shape; the shape and image lookups are in compute.tf.

resource "oci_core_instance" "watchtower" {
  compartment_id      = local.compartment_id
  availability_domain = local.micro_availability_domains[0]
  display_name        = var.watchtower_name
  shape               = "VM.Standard.E2.1.Micro" # fixed size, so no shape_config
  freeform_tags       = local.common_tags

  source_details {
    source_type             = "image"
    source_id               = data.oci_core_images.ubuntu_x86.images[0].id
    boot_volume_size_in_gbs = 50 # counts toward the 200 GB Always Free block storage
  }

  create_vnic_details {
    subnet_id        = oci_core_subnet.public.id
    assign_public_ip = true
    hostname_label   = var.watchtower_name
    # Nothing public: WireGuard for NetBird, and Gatus for the main VM and Defguard.
    nsg_ids = [oci_core_network_security_group.wireguard.id, oci_core_network_security_group.gatus.id]
  }

  metadata = {
    user_data = local.ssh_user_data
  }

  preserve_boot_volume = false

  lifecycle {
    ignore_changes = [source_details[0].source_id] # same reason as the A1 VM

    # Fails with a clear message instead of an "index out of range" error.
    precondition {
      condition     = length(local.micro_availability_domains) > 0
      error_message = "No availability domain in this region offers VM.Standard.E2.1.Micro."
    }
  }
}

# Gatus' API and dashboard (port 8080), for the main VM: Homepage's Gatus widget reads
# the check results from there, across the VCN. Devices on NetBird reach the dashboard
# directly, which this firewall never sees; devices on Defguard arrive with the NetBird
# VM's address (the rule below). See services/watchtower/README.md.
resource "oci_core_network_security_group" "gatus" {
  compartment_id = local.compartment_id
  vcn_id         = oci_core_vcn.main.id
  display_name   = "gatus-nsg"
  freeform_tags  = local.common_tags
}

# Defguard's gateway masquerades its clients as the NetBird VM, so admins on Defguard
# reach the dashboard from that VM's address (defguard.tf).
resource "oci_core_network_security_group_security_rule" "gatus_from_vpn_gateway" {
  network_security_group_id = oci_core_network_security_group.gatus.id
  direction                 = "INGRESS"
  protocol                  = "6" # TCP
  source                    = "${oci_core_instance.netbird.private_ip}/32"
  source_type               = "CIDR_BLOCK"
  description               = "Gatus dashboard, for Defguard clients"

  tcp_options {
    destination_port_range {
      min = 8080
      max = 8080
    }
  }
}

resource "oci_core_network_security_group_security_rule" "gatus_from_main_vm" {
  network_security_group_id = oci_core_network_security_group.gatus.id
  direction                 = "INGRESS"
  protocol                  = "6" # TCP
  source                    = "${oci_core_instance.arm_vm.private_ip}/32"
  source_type               = "CIDR_BLOCK"
  description               = "Gatus API, for Homepage on the main VM"

  tcp_options {
    destination_port_range {
      min = 8080
      max = 8080
    }
  }
}
