# Identity for read-only replicas: decrypt only. A replica that is compromised can open
# data keys it is shown, but it cannot wrap new data keys or touch key metadata.
# Replace @KEY@ with the Transit key name (stack.sh does this).

path "transit/decrypt/@KEY@" {
  capabilities = ["update"]
}

# Startup health check: RustFS lists the Transit mount (key names only, no key material).
# Without this the server refuses to start with a 403 from the Transit health check.
path "transit/keys" {
  capabilities = ["list"]
}
