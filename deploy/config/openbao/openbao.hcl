# OpenBao (roadmap 4.3): the projects' gocryptfs keys, read and written by the scripts-api alone
# (AppRole, policy scripts-api.hcl). Storage on the encrypted data disk; sealed at every start
# until infra/unlock.sh unseals it with the key the operator keeps.
#
# Integrated storage (raft) with a single node: OpenBao 2 has no "file" backend any more
# (measured: "unknown storage type file").
storage "raft" {
  path    = "/openbao/file"
  node_id = "openbao"
}

# control_net only, never published: TLS would add a CA to manage inside one VM's internal network.
listener "tcp" {
  address     = "0.0.0.0:8200"
  tls_disable = true
}

api_addr     = "http://openbao:8200"
cluster_addr = "http://openbao:8201"
ui           = false
log_level    = "warn"
