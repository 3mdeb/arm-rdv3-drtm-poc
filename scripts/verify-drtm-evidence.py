#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-3-Clause
#
# Verifier side of the DRTM + FIRME attestation PoC on the RD-V3 FVP.
#
# Evidence (see guest/firme-tpm-evidence.sh):
#   - a TPM2_Quote of the DRTM PCRs (17/18, SHA-384 bank) of the fTPM (the
#     TPM secure partition), with the verifier nonce, signed by an
#     attestation key (AK);
#   - the EK certificate of the fTPM (NV 0x01C00016), issued by the TPM SP
#     with the test EK CA, and a credential activation that ties the AK to
#     that EK; or, with the AK the TPM SP made persistent (fw-keys, TF-A 0032
#     and Trusted Services 0005), the FTPM_AK
#     software component of the PAT, which binds that AK to the platform
#     without a credential activation;
#   - the platform attestation token (PAT) from FIRME_ATTEST_PAT_GET, signed
#     by RSE, whose challenge is SHA-384(quote.msg || quote.sig). Its software
#     components vouch for the firmware (BL31 runs the DRTM DCE; the SPMC
#     and the TPM SP, FTPM_SP, run the fTPM);
#   - optionally the DRTM Event Log, replayed against the quoted PCRs.
#
# Commands:
#   nonce <out>                         new 48 byte nonce
#   make-credential <dir> <ca.crt> <out-cred> <out-secret>
#                                       check the EK certificate against the CA
#                                       and the EK public key, then make a
#                                       credential for the AK (tpm2-tools,
#                                       tpm2_makecredential -T none)
#   verify <dir> <nonce> [options]      check everything else
#   import <uart log> <dir>             extract the evidence that
#                                       "firme-tpm-evidence.sh export" printed
#                                       on the guest UART (the last one in the
#                                       log) into <dir>
#   event-log <uart log> <out>          extract the DRTM Event Log that BL31
#                                       printed on the secure UART
#                                       (DRTM_PRINT_EVENT_LOG=1, the last one in
#                                       the log) for verify --event-log
#   paste <file>...                     print shell commands that recreate the
#                                       files in the guest, to paste into its
#                                       console (credential, nonce)
#   cpak <bl1_2 hash> <out.pem> [--guk <file>] [--pat <token>]
#                                       derive the RSE CPAK (the IAK that signs
#                                       the platform token) public key like the
#                                       RSE runtime, for verify --iak
#
# Needs python3-cryptography; tpm2-tools only for make-credential.

import argparse
import base64
import io
import hashlib
import os
import re
import struct
import subprocess
import sys
import tarfile

from cryptography import x509
from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.asymmetric.utils import \
    encode_dss_signature
from cryptography.hazmat.primitives.ciphers import algorithms
from cryptography.hazmat.primitives import cmac
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

TPM_ALG_SHA256 = 0x000B
TPM_ALG_SHA384 = 0x000C
TPM_ALG_SHA512 = 0x000D
TPM_ALG_ECC = 0x0023
TPM_ALG_ECDSA = 0x0018
TPM_ALG_NULL = 0x0010
TPM_ECC_NIST_P384 = 0x0004
TPM_GENERATED_VALUE = 0xFF544347
TPM_ST_ATTEST_QUOTE = 0x8018

TPMA_FIXEDTPM = 0x00000002
TPMA_FIXEDPARENT = 0x00000010
TPMA_RESTRICTED = 0x00010000
TPMA_DECRYPT = 0x00020000
TPMA_SIGN = 0x00040000

HASHES = {
    TPM_ALG_SHA256: ("sha256", 32),
    TPM_ALG_SHA384: ("sha384", 48),
    TPM_ALG_SHA512: ("sha512", 64),
}

OID_TCG_KP_EK_CERT = x509.ObjectIdentifier("2.23.133.8.1")

failures = []


def ok(msg):
    print("  [ OK ] %s" % msg)


def bad(msg):
    print("  [FAIL] %s" % msg)
    failures.append(msg)


def info(msg):
    print("         %s" % msg)


def check(cond, msg):
    (ok if cond else bad)(msg)
    return cond


def read(path):
    with open(path, "rb") as f:
        return f.read()


# ---------------------------------------------------------------------------
# TPM structures


class Reader:
    """TPM structures are big endian, TCG event logs little endian."""

    def __init__(self, data, endian=">"):
        self.data = data
        self.pos = 0
        self.endian = endian

    def take(self, n):
        if self.pos + n > len(self.data):
            raise ValueError("truncated TPM structure")
        b = self.data[self.pos:self.pos + n]
        self.pos += n
        return b

    def u8(self):
        return self.take(1)[0]

    def u16(self):
        return struct.unpack(self.endian + "H", self.take(2))[0]

    def u32(self):
        return struct.unpack(self.endian + "I", self.take(4))[0]

    def u64(self):
        return struct.unpack(self.endian + "Q", self.take(8))[0]

    def tpm2b(self):
        return self.take(self.u16())


def parse_tpm2b_public(data):
    """TPM2B_PUBLIC (ECC) -> dict with the TPMT_PUBLIC bytes and fields."""
    r = Reader(data)
    area = r.tpm2b()
    p = Reader(area)
    pub = {"area": area}
    pub["type"] = p.u16()
    if pub["type"] != TPM_ALG_ECC:
        raise ValueError("not an ECC key")
    pub["nameAlg"] = p.u16()
    pub["attributes"] = p.u32()
    pub["authPolicy"] = p.tpm2b()
    sym = p.u16()
    if sym != TPM_ALG_NULL:
        p.u16()
        p.u16()
    pub["scheme"] = p.u16()
    if pub["scheme"] != TPM_ALG_NULL:
        pub["schemeHash"] = p.u16()
    pub["curve"] = p.u16()
    if p.u16() != TPM_ALG_NULL:
        p.u16()
    pub["x"] = p.tpm2b()
    pub["y"] = p.tpm2b()
    return pub


def tpm_name(pub):
    name, _ = HASHES[pub["nameAlg"]]
    return struct.pack(">H", pub["nameAlg"]) + \
        hashlib.new(name, pub["area"]).digest()


def ec_key_from_tpm(pub):
    if pub["curve"] != TPM_ECC_NIST_P384:
        raise ValueError("not a NIST P-384 key")
    return ec.EllipticCurvePublicNumbers(
        int.from_bytes(pub["x"], "big"), int.from_bytes(pub["y"], "big"),
        ec.SECP384R1()).public_key()


def parse_quote(msg):
    r = Reader(msg)
    q = {}
    q["magic"] = r.u32()
    q["type"] = r.u16()
    q["qualifiedSigner"] = r.tpm2b()
    q["extraData"] = r.tpm2b()
    q["clock"] = r.u64()
    q["resetCount"] = r.u32()
    q["restartCount"] = r.u32()
    q["safe"] = r.u8()
    q["firmwareVersion"] = r.u64()
    sels = []
    for _ in range(r.u32()):
        alg = r.u16()
        bitmap = r.take(r.u8())
        pcrs = [i for i in range(len(bitmap) * 8)
                if bitmap[i // 8] & (1 << (i % 8))]
        sels.append((alg, pcrs))
    q["pcrSelect"] = sels
    q["pcrDigest"] = r.tpm2b()
    return q


def parse_signature(sig):
    r = Reader(sig)
    alg = r.u16()
    if alg != TPM_ALG_ECDSA:
        raise ValueError("signature is not ECDSA (0x%04x)" % alg)
    hash_alg = r.u16()
    sig_r = int.from_bytes(r.tpm2b(), "big")
    sig_s = int.from_bytes(r.tpm2b(), "big")
    return hash_alg, encode_dss_signature(sig_r, sig_s)


# ---------------------------------------------------------------------------
# TCG2 crypto agile event log (DRTM Event Log)


def parse_event_log(data):
    """Return [(pcr, event type, {alg: digest}, event data)]."""
    r = Reader(data, "<")
    # First event: TCG_PCR_EVENT with the Spec ID Event03
    r.u32()
    r.u32()
    r.take(20)
    spec = Reader(r.take(r.u32()), "<")
    if spec.take(16).rstrip(b"\0") != b"Spec ID Event03":
        raise ValueError("not a crypto agile event log")
    spec.u32()          # platformClass
    spec.take(4)        # specVersionMinor/Major, specErrata, uintnSize
    sizes = {}
    for _ in range(spec.u32()):
        alg = spec.u16()
        sizes[alg] = spec.u16()
    events = []
    while r.pos < len(r.data):
        if len(r.data) - r.pos < 8 or r.data[r.pos:r.pos + 8] == bytes(8):
            break
        pcr = r.u32()
        etype = r.u32()
        digests = {}
        for _ in range(r.u32()):
            alg = r.u16()
            digests[alg] = r.take(sizes[alg])
        events.append((pcr, etype, digests, r.take(r.u32())))
    return events


def replay(events, alg, pcrs):
    name, size = HASHES[alg]
    values = {pcr: bytes(size) for pcr in pcrs}
    for pcr, _, digests, _ in events:
        if pcr in values and alg in digests:
            values[pcr] = hashlib.new(name, values[pcr] +
                                      digests[alg]).digest()
    return values


# ---------------------------------------------------------------------------
# Minimal CBOR (RFC 8949) decoder and encoder for the PAT (COSE_Sign1)


class Tag:
    def __init__(self, tag, value):
        self.tag = tag
        self.value = value


def cbor_decode(data, pos=0):
    ib = data[pos]
    major, ai = ib >> 5, ib & 0x1F
    pos += 1
    if ai < 24:
        val = ai
    elif ai in (24, 25, 26, 27):
        n = 1 << (ai - 24)
        val = int.from_bytes(data[pos:pos + n], "big")
        pos += n
    elif ai == 31 and major in (2, 3, 4, 5):
        val = None
    else:
        raise ValueError("unsupported CBOR item 0x%02x" % ib)

    if major == 0:
        return val, pos
    if major == 1:
        return -1 - val, pos
    if major in (2, 3):
        if val is None:
            chunks = []
            while data[pos] != 0xFF:
                chunk, pos = cbor_decode(data, pos)
                chunks.append(chunk)
            pos += 1
            out = b"".join(chunks) if major == 2 else "".join(chunks)
            return out, pos
        out = data[pos:pos + val]
        return (out if major == 2 else out.decode()), pos + val
    if major == 4:
        items = []
        while (val is None and data[pos] != 0xFF) or \
                (val is not None and len(items) < val):
            item, pos = cbor_decode(data, pos)
            items.append(item)
        return items, pos + (1 if val is None else 0)
    if major == 5:
        m = {}
        while (val is None and data[pos] != 0xFF) or \
                (val is not None and len(m) < val):
            k, pos = cbor_decode(data, pos)
            v, pos = cbor_decode(data, pos)
            m[k] = v
        return m, pos + (1 if val is None else 0)
    if major == 6:
        item, pos = cbor_decode(data, pos)
        return Tag(val, item), pos
    # major 7: simple values
    return {20: False, 21: True, 22: None}.get(val, val), pos


def cbor_head(major, n):
    if n < 24:
        return bytes([(major << 5) | n])
    for ai, size in ((24, 1), (25, 2), (26, 4), (27, 8)):
        if n < (1 << (8 * size)):
            return bytes([(major << 5) | ai]) + n.to_bytes(size, "big")
    raise ValueError("CBOR length too large")


def cbor_encode_sig_structure(protected, payload):
    """Sig_structure = ["Signature1", protected, h'', payload]"""
    out = cbor_head(4, 4)
    out += cbor_head(3, 10) + b"Signature1"
    out += cbor_head(2, len(protected)) + protected
    out += cbor_head(2, 0)
    out += cbor_head(2, len(payload)) + payload
    return out


def find_sign1(item):
    """Find a COSE_Sign1 whose payload has a nonce claim (10)."""
    if isinstance(item, Tag):
        if item.tag == 18:
            return item.value
        if isinstance(item.value, bytes):
            return find_sign1(cbor_decode(item.value)[0])
        return find_sign1(item.value)
    if isinstance(item, list):
        if len(item) == 4 and isinstance(item[2], bytes):
            return item
        for sub in item:
            found = find_sign1(sub)
            if found:
                return found
    if isinstance(item, dict):
        for sub in item.values():
            if isinstance(sub, bytes):
                try:
                    sub = cbor_decode(sub)[0]
                except Exception:
                    continue
            found = find_sign1(sub)
            if found:
                return found
    return None


# Software type of the fTPM EK measurement in the RSE token
FTPM_EK_SW_TYPE = "FTPM_EK"
# ... and of the AK the TPM SP makes persistent (TF-A 0032)
FTPM_AK_SW_TYPE = "FTPM_AK"
SW_COMPONENT_KEYS = {1: "type", 2: "measurement", 4: "version",
                     5: "signer-id", 6: "hash-alg"}


# ---------------------------------------------------------------------------


def ek_cert_checks(d, ca_path):
    print("EK certificate")
    ca = x509.load_pem_x509_certificate(read(ca_path))
    cert = x509.load_der_x509_certificate(read(os.path.join(d, "ek.crt")))
    try:
        ca.public_key().verify(cert.signature, cert.tbs_certificate_bytes,
                               ec.ECDSA(cert.signature_hash_algorithm))
        ok("signed by %s" % ca.subject.rfc4514_string())
    except InvalidSignature:
        bad("EK certificate signature does not verify with the EK CA")
    check(cert.issuer == ca.subject, "issuer is the EK CA")
    try:
        eku = cert.extensions.get_extension_for_class(
            x509.ExtendedKeyUsage).value
        check(OID_TCG_KP_EK_CERT in eku, "extKeyUsage tcg-kp-EKCertificate")
    except x509.ExtensionNotFound:
        bad("no extKeyUsage")
    try:
        san = cert.extensions.get_extension_for_class(
            x509.SubjectAlternativeName).value
        for name in san.get_values_for_type(x509.DirectoryName):
            for attr in name:
                info("%s = %s" % (attr.oid.dotted_string, attr.value))
    except x509.ExtensionNotFound:
        bad("no subjectAltName")

    ek = parse_tpm2b_public(read(os.path.join(d, "ek.pub")))
    nums = cert.public_key().public_numbers()
    check(nums.x.to_bytes(48, "big") == ek["x"] and
          nums.y.to_bytes(48, "big") == ek["y"],
          "certified key is the EK from tpm2_createek -G ecc384 (ek.pub)")
    check(ek["attributes"] & (TPMA_FIXEDTPM | TPMA_RESTRICTED |
                              TPMA_DECRYPT) ==
          (TPMA_FIXEDTPM | TPMA_RESTRICTED | TPMA_DECRYPT),
          "EK is a fixedTPM restricted decryption key")
    return ek


def ak_checks(d):
    ak = parse_tpm2b_public(read(os.path.join(d, "ak.pub")))
    name = tpm_name(ak)
    check(name == read(os.path.join(d, "ak.name")), "ak.name matches ak.pub")
    want = TPMA_FIXEDTPM | TPMA_FIXEDPARENT | TPMA_RESTRICTED | TPMA_SIGN
    check(ak["attributes"] & (want | TPMA_DECRYPT) == want,
          "AK is a fixedTPM restricted signing key")
    return ak, name


def cmd_nonce(args):
    with open(args.out, "wb") as f:
        f.write(os.urandom(48))


def cmd_make_credential(args):
    ek_cert_checks(args.dir, args.ca)
    print("Attestation key")
    _, name = ak_checks(args.dir)
    if failures:
        sys.exit("refusing to make a credential: %d check(s) failed" %
                 len(failures))
    secret = os.urandom(32)
    with open(args.secret, "wb") as f:
        f.write(secret)
    # -u: the EK as TPM2B_PUBLIC, -n: the AK name in hex
    subprocess.run(["tpm2_makecredential", "-T", "none",
                    "-u", os.path.join(args.dir, "ek.pub"),
                    "-s", args.secret, "-n", name.hex(),
                    "-o", args.out], check=True)
    print("Credential in %s, send it to the guest (activate)" % args.out)


def cca_instance_id(key):
    """TF-M: 0x01 || SHA-256 of the IAK as a CBOR COSE_Key
    {1 (kty): 2 (EC2), -1 (crv): 2 (P-384), -2: x, -3: y}, in that order."""
    n = (key.curve.key_size + 7) // 8
    pub = key.public_numbers()
    x, y = pub.x.to_bytes(n, "big"), pub.y.to_bytes(n, "big")
    cose_key = bytes([0xa4, 0x01, 0x02, 0x20, 0x02,
                      0x21, 0x58, n]) + x + bytes([0x22, 0x58, n]) + y
    return b"\x01" + hashlib.sha256(cose_key).digest()


def cmd_verify(args):
    d = args.dir
    nonce = read(args.nonce)

    if args.ca:
        ek_cert_checks(d, args.ca)

    print("Attestation key")
    ak, _ = ak_checks(d)
    fw_ak = os.path.exists(os.path.join(d, "ak.handle"))
    if args.secret:
        got = os.path.join(d, "secret.bin")
        check(os.path.exists(got) and read(got) == read(args.secret),
              "credential activated: AK is in the TPM of the certified EK")
    elif fw_ak:
        info("firmware AK (%s): the token's %s component binds it" %
             (read(os.path.join(d, "ak.handle")).decode().strip(),
              FTPM_AK_SW_TYPE))
    else:
        info("no --secret: AK not tied to the certified EK")

    print("TPM quote")
    msg = read(os.path.join(d, "quote.msg"))
    sig = read(os.path.join(d, "quote.sig"))
    q = parse_quote(msg)
    check(q["magic"] == TPM_GENERATED_VALUE and
          q["type"] == TPM_ST_ATTEST_QUOTE, "TPMS_ATTEST is a TPM quote")
    hash_alg, der_sig = parse_signature(sig)
    try:
        ec_key_from_tpm(ak).verify(
            der_sig, msg, ec.ECDSA(getattr(hashes, HASHES[hash_alg][0]
                                           .upper())()))
        ok("quote signature verifies with the AK")
    except InvalidSignature:
        bad("quote signature does not verify with the AK")
    check(q["extraData"] == nonce, "quote carries the verifier nonce")

    pcr_values = read(os.path.join(d, "pcrs.bin"))
    pos = 0
    quoted = {}
    for alg, pcrs in q["pcrSelect"]:
        name, size = HASHES[alg]
        for pcr in pcrs:
            quoted[(alg, pcr)] = pcr_values[pos:pos + size]
            pos += size
    pcr_digest = hashlib.sha384(pcr_values[:pos]).digest()
    check(pcr_digest == q["pcrDigest"] and pos == len(pcr_values),
          "pcrs.bin matches the quoted PCR digest")
    for (alg, pcr), value in sorted(quoted.items()):
        info("PCR %2u %s: %s" % (pcr, HASHES[alg][0], value.hex()))

    for spec in args.ref_pcr or []:
        pcr, value = spec.split("=", 1)
        key = (TPM_ALG_SHA384, int(pcr))
        check(quoted.get(key) == bytes.fromhex(value),
              "PCR %s equals its reference value" % pcr)

    event_log = args.event_log
    if not event_log and os.path.exists(os.path.join(args.dir,
                                                     "drtm-event-log.bin")):
        event_log = os.path.join(args.dir, "drtm-event-log.bin")
    if event_log:
        print("DRTM Event Log")
        info("from %s" % event_log)
        events = parse_event_log(read(event_log))
        info("%u events" % len(events))
        values = replay(events, TPM_ALG_SHA384, [17, 18])
        for pcr in (17, 18):
            if (TPM_ALG_SHA384, pcr) in quoted:
                check(values[pcr] == quoted[(TPM_ALG_SHA384, pcr)],
                      "replay of the event log gives the quoted PCR %u" % pcr)
    else:
        info("no --event-log: DRTM measurements not replayed")

    print("Platform attestation token (FIRME_ATTEST_PAT_GET)")
    challenge = hashlib.sha384(msg + sig).digest()
    info("expected challenge SHA-384(quote.msg || quote.sig): %s" %
         challenge.hex())
    pat_path = args.pat or os.path.join(d, "pat.cbor")
    if not os.path.exists(pat_path):
        bad("no platform attestation token (%s)" % pat_path)
    else:
        sign1 = find_sign1(cbor_decode(read(pat_path))[0])
        if sign1 is None:
            bad("no COSE_Sign1 in the platform attestation token")
        else:
            protected, _, payload, signature = sign1
            claims = cbor_decode(payload)[0]
            check(claims.get(10) == challenge,
                  "token challenge binds the TPM quote")
            info("profile: %s" % claims.get(265))
            info("lifecycle: 0x%04x" % claims.get(2395, 0))
            impl = claims.get(2396)
            if isinstance(impl, bytes):
                info("implementation id: %s" % impl.hex())
            for comp in claims.get(2399, []):
                desc = ", ".join(
                    "%s=%s" % (SW_COMPONENT_KEYS.get(k, k),
                               v.hex() if isinstance(v, bytes) else v)
                    for k, v in sorted(comp.items()))
                info("sw component: %s" % desc)
            # rdv3 BL31 measures the fTPM EK into an RSE slot (TF-A 0032):
            # SHA-256(32 zero bytes || SHA-256(EK TPMT_PUBLIC)), the RSE
            # extend of an empty slot
            ek_pub = parse_tpm2b_public(read(os.path.join(d, "ek.pub")))
            ek_measurement = hashlib.sha256(
                bytes(32) + hashlib.sha256(ek_pub["area"]).digest()).digest()
            ek_comps = [c for c in claims.get(2399, [])
                        if c.get(1) == FTPM_EK_SW_TYPE]
            if not ek_comps:
                bad("no %s software component: the token does not bind the "
                    "EK (firmware without TF-A 0032)" % FTPM_EK_SW_TYPE)
            else:
                check(len(ek_comps) == 1 and
                      ek_comps[0].get(2) == ek_measurement,
                      "token binds the EK of ek.pub (%s)" % FTPM_EK_SW_TYPE)
            # ... and the AK the TPM SP made persistent (TF-A 0032)
            ak_measurement = hashlib.sha256(
                bytes(32) + hashlib.sha256(ak["area"]).digest()).digest()
            ak_comps = [c for c in claims.get(2399, [])
                        if c.get(1) == FTPM_AK_SW_TYPE]
            if fw_ak and not ak_comps:
                bad("no %s software component: the token does not bind the "
                    "firmware AK (firmware without TF-A 0032)" %
                    FTPM_AK_SW_TYPE)
            elif fw_ak:
                check(len(ak_comps) == 1 and
                      ak_comps[0].get(2) == ak_measurement,
                      "token binds the AK of ak.pub (%s)" % FTPM_AK_SW_TYPE)
            elif ak_comps:
                info("AK of keys, not the firmware's: %s not checked" %
                     FTPM_AK_SW_TYPE)
            for spec in args.ref_component or []:
                ctype, value = spec.split("=", 1)
                match = [c for c in claims.get(2399, [])
                         if c.get(1) == ctype]
                check(bool(match) and match[0].get(2) ==
                      bytes.fromhex(value),
                      "sw component %s equals its reference value" % ctype)
            instance_id = claims.get(256)
            if isinstance(instance_id, bytes):
                info("instance id: %s" % instance_id.hex())
            if args.iak:
                iak = serialization.load_pem_public_key(read(args.iak))
                check(isinstance(iak, ec.EllipticCurvePublicKey) and
                      isinstance(iak.curve, ec.SECP384R1),
                      "IAK is an ECC P-384 key (ES384)")
                check(instance_id == cca_instance_id(iak),
                      "instance id is the hash of the IAK")
                r_s = int.from_bytes(signature[:len(signature) // 2], "big"), \
                    int.from_bytes(signature[len(signature) // 2:], "big")
                try:
                    iak.verify(encode_dss_signature(*r_s),
                               cbor_encode_sig_structure(protected, payload),
                               ec.ECDSA(hashes.SHA384()))
                    ok("token signature verifies with the IAK")
                except InvalidSignature:
                    bad("token signature does not verify with the IAK")
            else:
                info("no --iak: token signature not verified")

    print()
    if failures:
        print("FAILED: %d check(s)" % len(failures))
        sys.exit(1)
    print("All checks passed")


EVIDENCE_BEGIN = "-----BEGIN DRTM-POC EVIDENCE-----"
EVIDENCE_END = "-----END DRTM-POC EVIDENCE-----"


def uart_last_block(path, begin, end):
    """Lines of the last begin/end block in a saved UART log"""
    with open(path, "rb") as f:
        text = f.read().decode("ascii", "replace")
    # Drop terminal control sequences (bash prints ESC[?2004l before the
    # output of a command) and keep what a CR left visible on each line
    text = re.sub(r"\x1b(\[[0-9;?]*[ -/]*[@-~]|[@-Z\\-_])", "", text)
    lines = []
    for ln in text.split("\n"):
        parts = [p.strip("\t ") for p in ln.split("\r")]
        parts = [p for p in parts if p]
        lines.append(parts[-1] if parts else "")
    # The last block: the BEGIN line printed on its own, not one in an
    # echoed command line
    begins = [i for i, ln in enumerate(lines) if ln == begin]
    if not begins:
        sys.exit("no %s line in %s" % (begin, path))
    start = begins[-1] + 1
    try:
        stop = lines.index(end, start)
    except ValueError:
        sys.exit("the last %s block in %s has no end line" % (begin, path))
    return lines[start:stop]


def cmd_import(args):
    data = base64.b64decode(
        "".join(uart_last_block(args.log, EVIDENCE_BEGIN, EVIDENCE_END)),
        validate=True)
    os.makedirs(args.dir, exist_ok=True)
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as tar:
        for m in tar.getmembers():
            if not m.isfile() or os.path.basename(m.name) != m.name:
                sys.exit("unexpected member %r in the evidence" % m.name)
            src = tar.extractfile(m)
            with open(os.path.join(args.dir, m.name), "wb") as out:
                out.write(src.read())
            print("%s (%d bytes)" % (os.path.join(args.dir, m.name), m.size))


EVENT_LOG_BEGIN = "-----BEGIN DRTM EVENT LOG-----"
EVENT_LOG_END = "-----END DRTM EVENT LOG-----"


# RSE (TF-M platform/ext/target/arm/rse) CPAK derivation
LCM_TP_MODES = {"TCI": 0x111155AA, "PCI": 0x2222AA55, "VIRGIN": 0x000033CC}
# The CM dummy provisioning GUK, rse/common/provisioning/bundle_cm
RSE_DUMMY_GUK = bytes.fromhex("0123456789012345678901234567890123456789"
                              "012345678901234567890123")
P384_N = int("ffffffffffffffffffffffffffffffffffffffffffffffffc7634d81f4372ddf"
             "581a0db248b0a77aecec196accc52973", 16)


def rse_kdf_cmac(key, label, context, out_len=32):
    """cc3xx_lowlevel_kdf_cmac(): NIST SP 800-108 counter mode with the
    K0 = CMAC(label || 0 || context || L) of the RSE CryptoCell driver. The
    label includes the C string terminator."""
    fixed = label + b"\0" + context + struct.pack("<I", out_len)
    c = cmac.CMAC(algorithms.AES(key))
    c.update(fixed)
    k0 = c.finalize()
    out = b""
    for i in range(1, (out_len + 15) // 16 + 1):
        c = cmac.CMAC(algorithms.AES(key))
        c.update(struct.pack("<I", i) + fixed + k0)
        out += c.finalize()
    return out[:out_len]


def rse_cpak(guk, bl1_2_hash, tp_mode, lcs, reprovisioning_bits):
    """RSE BL1 rse_setup_cpak_seed() and TF-M tfm_plat_get_iak(): the seed
    comes from the GUK and the boot state SHA-256(tp mode || lcs ||
    reprovisioning bits || BL1_2 hash), the P-384 key from HKDF-SHA256 of
    the seed with the PSA key derivation (draw 48 bytes, reject
    k > n - 2, d = k + 1)."""
    boot_state = hashlib.sha256(struct.pack("<III", tp_mode, lcs,
                                            reprovisioning_bits) +
                                bl1_2_hash).digest()
    seed = rse_kdf_cmac(guk, b"BL1_CPAK_SEED_DERIVATION\0", boot_state)
    stream = HKDF(algorithm=hashes.SHA256(), length=48 * 16, salt=None,
                  info=b"").derive(seed)
    for i in range(0, len(stream), 48):
        k = int.from_bytes(stream[i:i + 48], "big")
        if k <= P384_N - 2:
            return ec.derive_private_key(k + 1, ec.SECP384R1()).public_key()
    raise ValueError("no P-384 key in the HKDF output")


def cmd_cpak(args):
    guk = read(args.guk) if args.guk else RSE_DUMMY_GUK
    bl1_2_hash = read(args.bl1_2_hash)
    if len(guk) != 32 or len(bl1_2_hash) != 32:
        sys.exit("the GUK and the BL1_2 hash must be 32 bytes")
    key = rse_cpak(guk, bl1_2_hash, LCM_TP_MODES[args.tp_mode],
                   int(args.lcs, 0), int(args.reprovisioning_bits, 0))
    with open(args.out, "wb") as f:
        f.write(key.public_bytes(serialization.Encoding.PEM,
                                 serialization.PublicFormat.SubjectPublicKeyInfo))
    print("CPAK public key in %s, instance id %s" %
          (args.out, cca_instance_id(key).hex()))
    if args.pat:
        sign1 = find_sign1(cbor_decode(read(args.pat))[0])
        claims = cbor_decode(sign1[2])[0] if sign1 else {}
        check(claims.get(256) == cca_instance_id(key),
              "instance id of %s matches" % args.pat)
        if failures:
            sys.exit("not the key of this token: check the BL1_2 hash, GUK, "
                     "TP mode, lifecycle and reprovisioning bits")


def cmd_event_log(args):
    data = bytes.fromhex(
        "".join(uart_last_block(args.log, EVENT_LOG_BEGIN, EVENT_LOG_END)))
    with open(args.out, "wb") as f:
        f.write(data)
    print("%s (%d bytes, %d events)" %
          (args.out, len(data), len(parse_event_log(data))))


def cmd_paste(args):
    for path in args.files:
        data = read(path)
        name = os.path.basename(path)
        print("base64 -d > %s <<'EOF'" % name)
        b64 = base64.b64encode(data).decode()
        for i in range(0, len(b64), 76):
            print(b64[i:i + 76])
        print("EOF")


def main():
    ap = argparse.ArgumentParser(
        description="Verifier of the RD-V3 DRTM + FIRME attestation PoC")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("nonce", help="write a new 48 byte nonce")
    p.add_argument("out")
    p.set_defaults(func=cmd_nonce)

    p = sub.add_parser("make-credential",
                       help="check the EK certificate, make a credential")
    p.add_argument("dir")
    p.add_argument("ca", help="EK CA certificate (PEM)")
    p.add_argument("out", help="credential for the guest")
    p.add_argument("secret", help="secret, kept by the verifier")
    p.set_defaults(func=cmd_make_credential)

    p = sub.add_parser("verify", help="verify the evidence")
    p.add_argument("dir")
    p.add_argument("nonce")
    p.add_argument("--ca", help="EK CA certificate (PEM)")
    p.add_argument("--secret", help="secret from make-credential")
    p.add_argument("--event-log", help="DRTM Event Log (TCG2 format, "
                   "default: <dir>/drtm-event-log.bin from the kernel)")
    p.add_argument("--ref-pcr", action="append", metavar="PCR=HEX",
                   help="reference SHA-384 value of a quoted PCR")
    p.add_argument("--pat", help="platform attestation token "
                   "(default: <dir>/pat.cbor)")
    p.add_argument("--iak", help="RSE initial attestation public key, the "
                   "CPAK (PEM, from the cpak command)")
    p.add_argument("--ref-component", action="append", metavar="TYPE=HEX",
                   help="reference measurement of a PAT sw component")
    p.set_defaults(func=cmd_verify)

    p = sub.add_parser("import",
                       help="extract the evidence from a guest UART log")
    p.add_argument("log", help="saved UART log of the guest")
    p.add_argument("dir")
    p.set_defaults(func=cmd_import)

    p = sub.add_parser("cpak", help="derive the RSE CPAK public key")
    p.add_argument("bl1_2_hash", help="BL1_2 hash (TF-M build: "
                   "cmake_build/<variant>/bin/bl1_2_padded_hash.bin)")
    p.add_argument("out", help="CPAK public key (PEM), for verify --iak")
    p.add_argument("--guk", help="GUK (default: the RSE dummy CM "
                   "provisioning GUK)")
    p.add_argument("--tp-mode", choices=sorted(LCM_TP_MODES), default="TCI")
    p.add_argument("--lcs", default="3", help="lifecycle state (3: secured)")
    p.add_argument("--reprovisioning-bits", default="0")
    p.add_argument("--pat", help="platform token to check the instance id "
                   "against")
    p.set_defaults(func=cmd_cpak)

    p = sub.add_parser("event-log",
                       help="extract the DRTM Event Log that BL31 printed "
                       "(DRTM_PRINT_EVENT_LOG=1) from a secure UART log")
    p.add_argument("log", help="saved secure UART log")
    p.add_argument("out", help="DRTM Event Log (for verify --event-log)")
    p.set_defaults(func=cmd_event_log)

    p = sub.add_parser("paste", help="print shell commands that recreate "
                       "files in the guest")
    p.add_argument("files", nargs="+")
    p.set_defaults(func=cmd_paste)

    args = ap.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
