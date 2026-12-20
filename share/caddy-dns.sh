# shellcheck shell=bash disable=SC2034
# DNS provider for Caddy's wildcard HTTPS certificate. Let's Encrypt issues
# wildcard certificates only through a DNS challenge, so Caddy needs your DNS
# provider's API. Sourced by provision.sh (which Caddy plugin to build in) and
# dev-init (which credentials to ask for, and the Caddyfile `dns` setting).
#
# To use another provider, change the values below, then run provision.sh and
# dev-init again. Plugins: https://github.com/caddy-dns. See the README section
# "Using another DNS provider" for a Route 53 example.

DNS_PROVIDER_NAME="Cloudflare"
# Caddy plugin; its module is dns.providers.<last part>, e.g. dns.providers.cloudflare
CADDY_DNS_PLUGIN="github.com/caddy-dns/cloudflare"
# The Caddyfile `dns` setting. {env.NAME} reads NAME from /etc/caddy/caddy.env.
CADDY_DNS_DIRECTIVE='dns cloudflare {env.CF_API_TOKEN}'
# Credentials dev-init asks for and saves in /etc/caddy/caddy.env.
DNS_CREDENTIAL_VARS=(CF_API_TOKEN)
DNS_CREDENTIAL_HELP="Create a Cloudflare API token with Zone > Zone > Read and Zone > DNS > Edit, limited to this one zone."
