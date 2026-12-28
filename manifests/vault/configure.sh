#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
CTX="${KUBE_CONTEXT:-minikube}"
v() { kubectl --context "$CTX" exec -i -n vault vault-0 -- env VAULT_ADDR=http://127.0.0.1:8200 VAULT_TOKEN=root vault "$@"; }
champ() { kubectl --context "$CTX" get secret postgres-secret -n db -o "jsonpath={.data.$1}" | base64 --decode; }

v secrets list </dev/null | grep -q '^database/' || v secrets enable database </dev/null

champ POSTGRES_PASSWORD | v write database/config/postgres \
  plugin_name=postgresql-database-plugin \
  allowed_roles=ro \
  connection_url='postgresql://{{username}}:{{password}}@postgres.db.svc.cluster.local:5432/todolist' \
  username="$(champ POSTGRES_USER)" \
  password=-

v write database/roles/ro \
  db_name=postgres \
  default_ttl=1h \
  max_ttl=24h \
  creation_statements="$(cat sql/creation.sql)" \
  revocation_statements="$(cat sql/revocation.sql)" \
  rollback_statements="$(cat sql/rollback.sql)" </dev/null

kubectl --context "$CTX" apply -f serviceaccount.yaml
v auth list </dev/null | grep -q '^kubernetes/' || v auth enable kubernetes </dev/null
v write auth/kubernetes/config kubernetes_host=https://kubernetes.default.svc:443 </dev/null
v policy write lecture-db - < policy-ro.hcl
v write auth/kubernetes/role/lecteur-db \
  bound_service_account_names=lecteur-db \
  bound_service_account_namespaces=todolist \
  audience=vault \
  token_policies=lecture-db \
  token_ttl=1h </dev/null
