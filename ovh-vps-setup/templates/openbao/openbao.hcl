ui            = true
disable_mlock = true          # recommended with raft storage
api_addr      = "http://openbao:8200"
cluster_addr  = "http://127.0.0.1:8201"

storage "raft" {
  path    = "/openbao/data"
  node_id = "openbao-1"
}

# TLS is off because this listener is only reachable from the host loopback and the
# internal "secrets" Docker network. If you ever expose it beyond the host, turn TLS on.
listener "tcp" {
  address     = "0.0.0.0:8200"
  tls_disable = 1
}

# Audit log, declared here: OpenBao >= 2.4 refuses "bao audit enable" through the API.
# Applied when OpenBao becomes active (after unseal) and on SIGHUP; rotated by logrotate.
audit "file" "file" {
  description = "Audit log, rotated weekly by /etc/logrotate.d/openbao-audit"
  options {
    file_path = "/openbao/logs/audit.log"
  }
}
