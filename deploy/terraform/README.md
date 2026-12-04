# Terraform

[main.tf](main.tf) renders [cloud-init.yaml.tftpl](cloud-init.yaml.tftpl) into `local.duktig_agent_user_data`. Pass that as the user data of your server resource, and every server created installs the agent at its first boot.

```bash
export TF_VAR_duktig_infra_token="YOUR_TOKEN"
terraform apply -var duktig_endpoint="https://YOUR-SUBDOMAIN.duktig.io/infra/mtr" -var server_name="web-01"
```

Variables: `duktig_endpoint`, `duktig_infra_token` (sensitive), `duktig_agent_version` (default `v1.1.0`, pin it), `server_name`.

The install runs only at first boot. The rendered user data contains the token, so keep the Terraform state in an encrypted remote backend.

The full guide, with examples for AWS, Hetzner, DigitalOcean and Google Cloud, several servers and what to know, is in the [main README](../../README.md#terraform).
