#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-3-Clause
#
# Guest side of the DRTM + FIRME attestation PoC (tpm2-tools, /dev/tpmrm0).
#
#   firme-tpm-evidence.sh keys <dir>
#       Create the EK (TCG template H-3, ECC P-384, the one BL31 certified),
#       read its certificate from NV 0x01C00016 and create an ECC P-384
#       attestation key (AK) under it. Writes ek.pub, ek.crt, ak.pub,
#       ak.name and the contexts ek.ctx, ak.ctx.
#
#   firme-tpm-evidence.sh fw-keys <dir>
#       Create the EK and read its certificate as keys does, and take the AK
#       BL31 created at boot, persistent at 0x81010100 (TF-A 0038), whose
#       public area the platform token measures (FTPM_AK): no credential
#       activation needed. Writes ek.pub, ek.crt, ak.pub, ak.name and
#       ak.handle.
#
#   firme-tpm-evidence.sh activate <dir> <credential>
#       Activate the credential the verifier made for the EK and the AK name
#       (proves the AK is in the same TPM as the certified EK). Writes the
#       recovered secret to <dir>/secret.bin.
#
#   firme-tpm-evidence.sh quote <dir> <nonce file> [pcr list]
#       Quote the DRTM PCRs (default sha384:17,18) with the verifier nonce,
#       with the AK of keys (ak.ctx) or of fw-keys (ak.handle).
#       Writes quote.msg (TPMS_ATTEST), quote.sig (TPMT_SIGNATURE),
#       pcrs.bin (the quoted PCR values, in PCR index order) and
#       pat-challenge.bin = SHA-384(quote.msg || quote.sig), the challenge
#       for FIRME_ATTEST_PAT_GET. Also copies the DRTM event log of the
#       kernel (securityfs drtm/binary_event_log) to drtm-event-log.bin.
#
#   firme-tpm-evidence.sh pat <dir>
#       Get the platform attestation token for pat-challenge.bin through
#       configfs-tsm (kernel arm-firme driver, CONFIG_ARM_FIRME_ATTEST).
#       Writes pat.cbor.
#
#   firme-tpm-evidence.sh evidence <dir> <nonce file>
#       fw-keys, quote and pat in one go: the evidence of one nonce with the
#       firmware AK, for a background-check verifier (OSFV, Veraison).
#
#   firme-tpm-evidence.sh export <dir>
#       Print the files of <dir> as a base64 tar between
#       "-----BEGIN DRTM-POC EVIDENCE-----" and "-----END ...-----" lines, so
#       they can be taken from the saved UART log of a guest without network
#       (verify-drtm-evidence.py import <uart log> <dir>).
#
# Copy <dir> to the verifier (drtm-poc/scripts/verify-drtm-evidence.py).

set -euo pipefail

export TPM2TOOLS_TCTI=${TPM2TOOLS_TCTI:-device:/dev/tpmrm0}

EK_CERT_NV_INDEX=0x01C00016
# The AK BL31 makes persistent (TF-A FTPM_AK_HANDLE)
FW_AK_HANDLE=0x81010100
DRTM_EVENT_LOG=/sys/kernel/security/drtm/binary_event_log
TSM_REPORT=/sys/kernel/config/tsm/report
# TCG EK Credential Profile 2.5, SHA-384 policies of the high range EKs
EK_POLICY_A_SHA384=8bbf2266537c171cb56e403c4dc1d4b64f432611dc386e6f532050c3278c930e143e8bb1133824ccb431053871c6db53
EK_POLICY_C_SHA384=d6032ce61f2fb3c240eb3cf6a33237ef2b6a16f4293c22b455e261cffd217ad5b4947c2d73e63005eed2dc2b3593d165

hexdump_() {
	od -An -v -tx1 "$1" | tr -d ' \n'
}

unhex() {
	printf "$(printf '%s' "$1" | sed 's/../\\x&/g')"
}

usage() {
	sed -n '4,47p' "$0" | sed 's/^# \{0,1\}//'
	exit 1
}

cmd_keys() {
	local d=$1

	mkdir -p "$d"
	tpm2_createek -G ecc384 -c "$d/ek.ctx" -u "$d/ek.pub"
	tpm2_nvread "$EK_CERT_NV_INDEX" -C o -o "$d/ek.crt"
	tpm2_createak -C "$d/ek.ctx" -c "$d/ak.ctx" -G ecc384 -g sha384 \
		-s ecdsa -u "$d/ak.pub" -n "$d/ak.name"
	echo "EK, EK certificate and AK in $d"
}

cmd_fw_keys() {
	local d=$1

	mkdir -p "$d"
	rm -f "$d/ak.ctx"
	tpm2_createek -G ecc384 -c "$d/ek.ctx" -u "$d/ek.pub" >/dev/null
	tpm2_nvread "$EK_CERT_NV_INDEX" -C o -o "$d/ek.crt"
	tpm2_readpublic -c "$FW_AK_HANDLE" -o "$d/ak.pub" -n "$d/ak.name" \
		>/dev/null
	echo "$FW_AK_HANDLE" > "$d/ak.handle"
	echo "EK, EK certificate and the firmware AK ($FW_AK_HANDLE) in $d"
}

cmd_activate() {
	local d=$1 cred=$2 session

	session=$(mktemp)
	trap 'tpm2_flushcontext "$session" 2>/dev/null || true; rm -f "$session" "$d/policy-a.bin" "$d/policy-c.bin"' RETURN
	# EK policy of the high range templates (EK Credential Profile 2.5):
	# PolicyB = PolicyOR(PolicyA, PolicyC), with
	# PolicyA = PolicySecret(TPM_RH_ENDORSEMENT), the branch satisfied here,
	# PolicyC = PolicyAuthorizeNV of the TCG EK policy NV index. The session
	# uses the EK name algorithm (SHA-384).
	unhex "$EK_POLICY_A_SHA384" > "$d/policy-a.bin"
	unhex "$EK_POLICY_C_SHA384" > "$d/policy-c.bin"
	tpm2_startauthsession --policy-session -g sha384 -S "$session"
	tpm2_policysecret -S "$session" -c e >/dev/null
	tpm2_policyor -S "$session" \
		-l "sha384:$d/policy-a.bin,$d/policy-c.bin" >/dev/null
	tpm2_activatecredential -c "$d/ak.ctx" -C "$d/ek.ctx" -i "$cred" \
		-o "$d/secret.bin" -P "session:$session"
	echo "Credential activated, secret in $d/secret.bin"
}

cmd_quote() {
	local d=$1 nonce=$2 pcrs=${3:-sha384:17,18} ak

	if [ -f "$d/ak.ctx" ]; then
		ak=$d/ak.ctx
	elif [ -f "$d/ak.handle" ]; then
		ak=$(cat "$d/ak.handle")
	else
		echo "no AK in $d, run keys or fw-keys first" >&2
		exit 1
	fi
	tpm2_quote -c "$ak" -l "$pcrs" -g sha384 \
		-q "$(hexdump_ "$nonce")" \
		-m "$d/quote.msg" -s "$d/quote.sig"
	tpm2_pcrread "$pcrs" -o "$d/pcrs.bin" >/dev/null
	echo "$pcrs" > "$d/pcr-selection.txt"
	cat "$d/quote.msg" "$d/quote.sig" | openssl dgst -sha384 -binary \
		> "$d/pat-challenge.bin"
	echo "Quote in $d, FIRME_ATTEST_PAT_GET challenge (SHA-384):"
	hexdump_ "$d/pat-challenge.bin"; echo

	mountpoint -q /sys/kernel/security ||
		mount -t securityfs securityfs /sys/kernel/security || true
	if [ -r "$DRTM_EVENT_LOG" ]; then
		cat "$DRTM_EVENT_LOG" > "$d/drtm-event-log.bin"
		echo "DRTM event log in $d/drtm-event-log.bin" \
			"($(stat -c %s "$d/drtm-event-log.bin") bytes)"
	else
		echo "no $DRTM_EVENT_LOG (kernel without the DRTM event log" \
			"patch, or no DRTM launch)" >&2
	fi
}

cmd_pat() {
	local d=$1 r provider

	[ -f "$d/pat-challenge.bin" ] ||
		{ echo "no $d/pat-challenge.bin, run quote first" >&2; exit 1; }
	mountpoint -q /sys/kernel/config ||
		mount -t configfs configfs /sys/kernel/config
	[ -d "$TSM_REPORT" ] || {
		echo "no $TSM_REPORT: kernel without CONFIG_ARM_FIRME_ATTEST, or" \
			"no FIRME attestation service (dmesg | grep arm-firme)" >&2
		exit 1
	}
	r=$TSM_REPORT/drtm-poc.$$
	mkdir "$r"
	trap 'rmdir "$r" 2>/dev/null || true' RETURN
	provider=$(cat "$r/provider")
	[ "$provider" = arm_firme ] ||
		{ echo "TSM provider is $provider, not arm_firme" >&2; exit 1; }
	cat "$d/pat-challenge.bin" > "$r/inblob"
	cat "$r/outblob" > "$d/pat.cbor"
	echo "Platform attestation token in $d/pat.cbor" \
		"($(stat -c %s "$d/pat.cbor") bytes)"
}

cmd_export() {
	local d=$1

	[ -d "$d" ] || { echo "no directory $d" >&2; exit 1; }
	# Only the evidence, not the TPM object contexts or the temporary files
	echo "-----BEGIN DRTM-POC EVIDENCE-----"
	tar -C "$d" -czf - --ignore-failed-read \
		$(cd "$d" && ls ek.pub ek.crt ak.pub ak.name ak.handle secret.bin quote.msg \
			quote.sig pcrs.bin pcr-selection.txt pat-challenge.bin \
			pat.cbor drtm-event-log.bin 2>/dev/null) | base64 -w 76
	echo "-----END DRTM-POC EVIDENCE-----"
}

[ $# -ge 2 ] || usage
case $1 in
keys)		cmd_keys "$2" ;;
fw-keys)	cmd_fw_keys "$2" ;;
evidence)	[ $# -eq 3 ] || usage
		cmd_fw_keys "$2"; cmd_quote "$2" "$3"; cmd_pat "$2" ;;
activate)	[ $# -eq 3 ] || usage; cmd_activate "$2" "$3" ;;
quote)		[ $# -ge 3 ] || usage; cmd_quote "$2" "$3" "${4:-}" ;;
pat)		cmd_pat "$2" ;;
export)		cmd_export "$2" ;;
*)		usage ;;
esac
