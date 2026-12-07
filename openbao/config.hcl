ui = true

storage "raft" {
  path    = "/openbao/data"
  node_id = "bao-1"
}

listener "tcp" {
  address         = "0.0.0.0:8200"
  cluster_address = "0.0.0.0:8201"
  # TLS is terminated by Traefik; Newt reaches this listener over plain HTTP on the internal network.
  tls_disable     = 1
}

api_addr     = "https://$HOST"
cluster_addr = "https://bao-1:8201"
