# Example OpenBao Agent configuration for a service instance (nginx).
# Copy to /etc/openbao-agent/nginx/agent.hcl and adjust the URL, PKI mount,
# role, names, and staging owner. Create the service user first:
#   useradd --system --user-group --no-create-home --home-dir /var/lib/openbao/nginx \
#     --shell /sbin/nologin openbao-agent-nginx

vault {
  address = "https://openbao.example.internal:8200"
  # ca_cert = "/etc/openbao-agent/nginx/bootstrap-ca.pem"
}

auto_auth {
  method "approle" {
    config = {
      role_id_file_path = "/var/lib/openbao/nginx/role-id"
      secret_id_file_path = "/var/lib/openbao/nginx/secret-id"
      remove_secret_id_file_after_reading = false
    }
  }
}

template_config {
  exit_on_retry_failure = false
  static_secret_render_interval = "5m"
}

template {
  contents = <<EOT
{{- with pkiCert "pki-service/issue/nginx" "common_name=nginx.example.internal" "alt_names=nginx.example.internal" "ip_sans=" -}}
{{ .Cert }}
{{ .CA }}
{{ .Key }}
{{- .Key | writeToFile "/var/lib/openbao/nginx/staging/key.pem" "openbao-agent-nginx" "openbao-agent-nginx" "0600" -}}
{{- .CA | writeToFile "/var/lib/openbao/nginx/staging/ca-chain.pem" "openbao-agent-nginx" "openbao-agent-nginx" "0644" -}}
{{- .Cert | writeToFile "/var/lib/openbao/nginx/staging/cert.pem" "openbao-agent-nginx" "openbao-agent-nginx" "0644" -}}
{{- end -}}
EOT
  destination = "/var/lib/openbao/nginx/staging/bundle.pem"
  perms = "0600"
  error_on_missing_key = true
}
