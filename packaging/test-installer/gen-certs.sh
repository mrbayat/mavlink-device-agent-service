#!/usr/bin/env bash
# Generate CA + client cert/key with CN=$1 into $2/
set -euo pipefail
CN="${1:?cn}"
OUT="${2:?outdir}"
mkdir -p "${OUT}"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -days 365 -nodes \
  -subj "/CN=mavlink-ops-ca" -keyout "${OUT}/ca.key" -out "${OUT}/ca.pem" >/dev/null 2>&1
openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
  -subj "/CN=${CN}" -keyout "${OUT}/client.key" -out "${OUT}/client.csr" >/dev/null 2>&1
openssl x509 -req -in "${OUT}/client.csr" -CA "${OUT}/ca.pem" -CAkey "${OUT}/ca.key" \
  -CAcreateserial -days 365 -out "${OUT}/client.pem" >/dev/null 2>&1
rm -f "${OUT}/client.csr" "${OUT}/ca.key" "${OUT}/ca.srl"
