# What the scripts-api may do in OpenBao: the projects' keys (KV v2 at exec-keys), nothing else.
# Create, read and destroy; never list (it never needs to know which projects have keys).
path "exec-keys/data/projects/*" {
  capabilities = ["create", "read", "update"]
}

path "exec-keys/metadata/projects/*" {
  capabilities = ["delete"]
}
