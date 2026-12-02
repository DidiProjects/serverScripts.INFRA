# What the scripts-api may do in OpenBao (KV v2 at exec-keys), nothing else: the projects' keys and
# the external services' webhook secrets (API roadmap 8.3). Create, read and destroy; never list.
path "exec-keys/data/projects/*" {
  capabilities = ["create", "read", "update"]
}

path "exec-keys/metadata/projects/*" {
  capabilities = ["delete"]
}

path "exec-keys/data/clients/*" {
  capabilities = ["create", "read", "update"]
}

path "exec-keys/metadata/clients/*" {
  capabilities = ["delete"]
}
