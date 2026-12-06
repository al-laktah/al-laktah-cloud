# Rendered by deploy.sh with `op inject`, which swaps each secret reference below
# for its value from 1Password. It reads comments too, so keep references out of them.
# Commit this file; never commit a rendered .env.
POSTGRES_PASSWORD={{ op://Homelab/Defguard/postgres_password }}
