# Terraform

[main.tf](main.tf) renders [cloud-init.yaml.tftpl](cloud-init.yaml.tftpl) into `local.duktig_agent_user_data`. Pass that as the user data of your server resource, and every server created installs the agent at first boot.

```bash
export TF_VAR_duktig_infra_token="YOUR_TOKEN"
terraform apply -var duktig_endpoint="https://YOUR-SUBDOMAIN.duktig.io/infra/mtr" -var server_name="web-01"
```

Keep the token out of git. The rendered user data contains it, so treat Terraform state as a secret.
