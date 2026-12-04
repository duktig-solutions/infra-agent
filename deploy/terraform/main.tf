# Install the Duktig Infra Agent on every new server created by Terraform.
#
# Use local.duktig_agent_user_data as the user data of your server resource.
# AWS: user_data. Hetzner, DigitalOcean: user_data. GCP: metadata = { user-data = ... }.
#
# Keep the token out of git: set TF_VAR_duktig_infra_token or use a secret store.

variable "duktig_endpoint" {
  type        = string
  description = "Ingest endpoint, for example https://YOUR-SUBDOMAIN.duktig.io/infra/mtr"
}

variable "duktig_infra_token" {
  type        = string
  sensitive   = true
  description = "Infra token from the Duktig Infrastructure section"
}

variable "duktig_agent_version" {
  type        = string
  default     = "v1.1.0"
  description = "Release tag of the agent. Pin it in production."
}

variable "server_name" {
  type        = string
  description = "Name shown in the Duktig dashboard"
}

locals {
  duktig_agent_user_data = templatefile("${path.module}/cloud-init.yaml.tftpl", {
    endpoint      = var.duktig_endpoint
    token         = var.duktig_infra_token
    agent_version = var.duktig_agent_version
    name          = var.server_name
  })
}

# Example (replace with your own resource):
#
# resource "aws_instance" "web" {
#   ami           = "ami-xxxxxxxx"
#   instance_type = "t3.small"
#   user_data     = local.duktig_agent_user_data
#   tags          = { Name = var.server_name }
# }
