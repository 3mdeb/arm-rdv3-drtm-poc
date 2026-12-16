#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-3-Clause
#
# Generate a test CA for the EK certificates of the TPM secure partition.
#
#   gen-ek-ca.sh [out-dir]     (default: keys/ next to this script's parent)
#
# Writes ek-ca.key (ECC NIST P-384, SEC1 PEM) and ek-ca.crt (self-signed,
# 100 years). The TPM SP embeds the private key and signs the EK certificate
# with it on every cold boot, so this CA is only good for a proof of concept: anyone
# with the firmware image can issue EK certificates. Verifiers trust ek-ca.crt.
#
# Existing files are not overwritten.

set -euo pipefail

out=${1:-$(cd "$(dirname "$0")/.." && pwd)/keys}
key=$out/ek-ca.key
crt=$out/ek-ca.crt

if [ -e "$key" ] || [ -e "$crt" ]; then
	echo "$key or $crt already exists, not overwriting" >&2
	exit 1
fi

mkdir -p "$out"
umask 077
openssl ecparam -name secp384r1 -genkey -noout -out "$key"
umask 022
openssl req -new -x509 -key "$key" -sha384 -days 36500 \
	-subj "/O=3mdeb/OU=RD-V3 DRTM PoC/CN=EL3 fTPM test EK CA" \
	-addext basicConstraints=critical,CA:TRUE \
	-addext keyUsage=critical,keyCertSign,cRLSign \
	-addext subjectKeyIdentifier=hash \
	-out "$crt"
chmod 644 "$key"

openssl x509 -in "$crt" -noout -subject -fingerprint -sha256
