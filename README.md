# RD-V3 FVP: DRTM PoC with an EL3 firmware TPM

The TPM is a firmware TPM running in TF-A BL31 (EL3); TF-A also provides the
DRTM service, and the Debian kernel is rebuilt with the DRTM launch support.
TF-A, TF-RMM and tf-a-tests are upstream versions with the FIRME (DEN0149)
services. The fTPM has an EK certificate, so a TPM quote of the DRTM PCRs can
be bound to the RSE platform attestation token from `FIRME_ATTEST_PAT_GET`;
see [FIRME attestation with DRTM evidence](#firme-attestation-with-drtm-evidence).

## Licensing

- Files written for this repository (scripts, documentation, guest helpers)
  are under BSD-3-Clause; see `LICENSE`.
- Each patch keeps the license of the project it modifies:
  - `patches/tf-a/`: BSD-3-Clause (Trusted Firmware-A)
  - `patches/edk2-platforms/`: BSD-2-Clause-Patent (EDK2)
  - `patches/tf-a-tests/`: BSD-3-Clause (TF-A Tests)
  - `patches/tf-m/`: BSD-3-Clause (Trusted Firmware-M)
  - `patches/build-scripts/`, `patches/container-scripts/`: the license of
    Arm's reference-design scripts
  - `kernel/drtm-patches/`: GPL-2.0-only (Linux kernel)
- The kernel configuration and Debian certificates under `kernel/` come
  from Debian and keep their original terms.
- The firmware TPM is built from `ms-tpm-20-ref` with its wolfSSL
  (wolfCrypt) submodule. The pinned wolfSSL commit is GPL-2.0-or-later or
  commercial, and wolfSSL 5.8.2 and later is GPLv3 or commercial. A firmware
  image that includes it carries those terms. This proof of concept is for
  evaluation.

## Quick start

### 1. Get the sources

Install dependencies:

```bash
# install repo and xterm with package manager
sudo dnf install xterm repo
sudo apt-get install xterm repo
```

The `pinned-rdv3-drtm.xml` manifest in `infra-refdesign-manifests` is Arm's
`pinned-rdv3.xml` (RD-INFRA-2025.07.03) with upstream TF-A (`integration`),
TF-RMM (`main`) and tf-a-tests (`master`) from git.trustedfirmware.org in
place of the RD-INFRA forks, plus this repository (`drtm-poc`),
`ms-tpm-20-ref` (with its wolfSSL submodule), and for the attestation tests
OSFV (`open-source-firmware-validation`) and `veraison-schemes`. TF-M (RSE)
stays at RD-INFRA-2025.07.03.

```sh
mkdir rd-infra && cd rd-infra
repo init -u https://github.com/3mdeb/infra-refdesign-manifests -m pinned-rdv3-drtm.xml --depth=1
repo sync -c -j $(nproc) --fetch-submodules --force-sync --no-clone-bundle
```

### 2. Patch tf-a, edk2-platforms, tf-a-tests, build-scripts, container-scripts and tf-m

```sh
drtm-poc/scripts/apply-patches.sh
```

This applies `patches/<repo>/` with `git am` onto a local `rdv3-drtm-poc`
branch in each repository (`-c` only checks, `-n` leaves the changes
uncommitted). It skips patches that are already applied, so run it again
after every `repo sync`. See [Sources](#sources) for details.

### 3. Container setup

```bash
./container-scripts/container.sh build
./container-scripts/container.sh -v $PWD/ run
```

### 4. Build the firmware

In the RD-INFRA build container, as for the stock RD-V3 software stack:

```sh
PLAT_ENABLE_EL3_FTPM=1 PLAT_ENABLE_DRTM=1 ./build-scripts/build-test-uefi.sh -p rdv3 all
```

`PLAT_ENABLE_EL3_FTPM=1` adds the EL3 fTPM to TF-A and the TCG2 stack to EDK2.
`PLAT_ENABLE_DRTM=1` adds the DRTM service to TF-A. The fTPM can also be built
on its own, without DRTM. With the fTPM, BL31 also provisions an EK
certificate signed by the test CA in `keys/` (`PLAT_FTPM_EK_CA_DIR=` empty
disables it, or points to another CA directory with `ek-ca.key` and
`ek-ca.crt`).

### 5. Build the Debian image with the DRTM kernel

On a Linux host with docker, in a work directory on a local file system (not
a virtiofs/9p share):

```sh
drtm-poc/scripts/build-drtm-debian-image.sh drtm-image
```

This downloads the Debian 13 nocloud arm64 image and rebuilds its kernel from
the Debian sources with the DRTM patches. It then copies the kernel and the
guest scripts to `/root/drtm-poc` in the image. The script also sets the root
password to `debian` to skip the initial system configuration.

See also [One-shot: Debian image with the DRTM
kernel](#one-shot-debian-image-with-the-drtm-kernel).

### 6. Boot on the FVP

```sh
cd model-scripts/rdinfra
export MODEL=/path/to/FVP_RD_V3/models/Linux64_GCC-9.3/FVP_RD_V3
./distro.sh -p rdv3 -d ../../drtm-image/debian-13-nocloud-arm64-20260914-2601.raw
```

The Debian console is on telnet (telnet port may change per model invocation
if not using headless mode `-j` in `distro.sh` command, check model log to
determine the port). The EDK2 firmware and OS console is on
`terminal_ns_uart0` and TF-A firmware debug log is on `terminal_sec_uart`.

Log in as `root` with the `debian` password. Install the DRTM kernel for the
next boot only, then reboot:

```sh
/root/drtm-poc/install-rebuilt-kernel.sh /root/drtm-poc/vmlinuz-6.12.107+deb13-arm64.drtm drtm
reboot -f
```

The model may not restart. If it does not, simply run the `distro.sh` command
again and connect to telnet:

```sh
# kill existing model process
kill `pgrep FVP_RD_V3`
./distro.sh -p rdv3 -d ../../drtm-image/debian-13-nocloud-arm64-20260914-2601.raw
```

Expected results:

* secure UART: `DRTM service handler: dynamic launch`, then
  `DRTM: fTPM PCR17-22 reset (D-CRTM, locality 4)`;
* kernel log: `DRTM: launch completed`;
* `/sys/class/tpm/tpm0/pcr-sha384/17` and `18` hold the DRTM measurements, and
  the SHA-256 bank of PCR 17/18 stays at zero.

### 7. Run the FIRME attestation tests (OSFV)

The manifest checks out OSFV (`open-source-firmware-validation`, branch
`firme-attestation`) and the Veraison schemes (`veraison-schemes`). The
`firme-attestation` suite runs the FVP as the device under test and a local
Veraison deployment with the `firme-rdv3` scheme as the verifier, on the same
host (docker needed). It provisions the references from the first boot it
sees (trust on first use) and checks the platform token, the TPM quote of the
DRTM PCRs that the token binds, the DRTM event log and a restart of the model.
[`firme-attestation/README.md`](../open-source-firmware-validation/firme-attestation/README.md)
in OSFV describes the verifier's contract, the tests (FAT001-FAT003) and the
variables.

1. Build an image that boots the DRTM kernel by default and has tpm2-tools,
   with the model stopped:

   ```sh
   INSTALL=default drtm-poc/scripts/build-drtm-debian-image.sh drtm-image
   drtm-poc/scripts/add-guest-tools.sh drtm-image/debian-13-nocloud-arm64-20260914-2601.raw
   ```

2. Set up OSFV (Python virtualenv); the next steps run in its directory:

   ```sh
   cd open-source-firmware-validation
   python3 -m virtualenv venv && source venv/bin/activate
   pip install -r requirements.txt
   ```

3. Derive the platform's initial attestation key (IAK, the RSE CPAK), the
   verifier's trust anchor, from the TF-M build:

   ```sh
   ../drtm-poc/scripts/verify-drtm-evidence.py cpak \
       ../tf-m/cmake_build/rdv3/0/bin/bl1_2_padded_hash.bin iak.pem
   ```

4. Deploy Veraison with the schemes and check it:

   ```sh
   scripts/veraison.sh deploy \
       -s firme=$PWD/../veraison-schemes/firme \
       -s firme-rdv3=$PWD/../veraison-schemes/firme-rdv3
   eval "$(scripts/veraison.sh env)"
   scripts/veraison.sh check \
       'application/cmw+cbor; cmwc_t="tag:3mdeb.com,2026:firme-rdv3#1.0.0"'
   ```

5. Start the model (headless, console on telnet port 5500) and run the suite
   in the same shell, which has the verifier's environment (`VERAISON_CA`):

   ```sh
   export MODEL=/path/to/FVP_RD_V3/models/Linux64_GCC-9.3/FVP_RD_V3
   export RDV3_MODEL_SCRIPTS=$PWD/../model-scripts/rdinfra
   export RDV3_DISK_IMAGE=$PWD/../drtm-image/debian-13-nocloud-arm64-20260914-2601.raw
   scripts/rdv3-fvp.sh start
   FIRME_ATTESTATION_IAK=$PWD/iak.pem CONFIG=arm-rdv3-fvp-drtm \
       RTE_IP=127.0.0.1 SNIPEIT_NO=1 scripts/run.sh firme-attestation
   ```

   The suite waits for the boot (up to an hour on the FVP) and for the DRTM
   launch, and FAT003.001 restarts the model with the same environment. All
   nine tests pass; the logs are in `logs/arm-rdv3-fvp-drtm/`.
   `scripts/rdv3-fvp.sh stop` stops the model.

   The model's telnet port takes one connection: start the model again for
   every run, or pass `-v RDV3_FVP_RESTART:True` to `scripts/run.sh` to have
   the suite start it, and follow the console with `tail -f` on the UART log
   that `start` prints instead of connecting with telnet.

## EL3 fTPM (TF-A BL31, CRB with Arm SMC start method)

The MS TPM 2.0 reference implementation (ms-tpm-20-ref, wolfCrypt backend)
runs inside BL31. The OS uses the standard TCG CRB interface with ACPI TPM2
start method 11: it writes the command into the CRB buffer, sets START and
issues SiP SMC `0x82000200`; BL31 runs the command and clears START.
This is PoC code: the TPM NV state is volatile (re-manufactured on every cold
boot, so the SRK changes each boot), and entropy falls back to a timer-seeded
PRNG when FEAT_RNG is not implemented. The EK stays the same across boots: on
RD-V3 the endorsement seed comes from the RSE hardware unique key, see
[Endorsement seed](#endorsement-seed-tf-a-0036-tf-m-0001).

### Memory layout (`NRD_EL3_FTPM=1`)

| Region             | Base         | Size  | PAS    |
|--------------------|--------------|-------|--------|
| BL31 (moved, incl. fTPM) | `0xF7000000` | 4 MB  | Root   |
| CRB control area   | `0xF7400040` | 0x30  | NS     |
| CRB cmd/rsp buffer | `0xF7401000` | 4 KB  | NS     |

Both regions are in `NRD_CSS_CARVEOUT_RESERVED`, outside the DRAM that
UEFI reports to the OS (ends at `0xF3000000`). BL31 no longer fits in SRAM
(148 KB), so it is linked to and loaded at the DRAM region above.

### ms-tpm-20-ref v1.83 configuration

ms-tpm-20-ref v1.83 expects the integrator to provide `TpmConfiguration`.
`drivers/tpm/ftpm/lib/config/TpmConfiguration/` comes first on the include
path and wraps the upstream headers (`#include_next`):

* `TpmBuildSwitches.h`: no simulator (`SIMULATION`, debug RNG, crypto
  library reporting), no hosted-libc start-up checks, no force-failure test
  hook (it prints to `stderr`), no `FAIL_TRACE`;
* `TpmProfile_Common.h`: the algorithm set of the earlier profile the PoC was
  validated with: no Camellia, ECMQV, SM2, P-192/P-224/P-521/BN-P638 or RSA
  3072/4096.

Upstream also disables `TPM2_CertifyX509` by default (`CC_CertifyX509`).

### Sources

```sh
ms-tpm-20-ref  ee21db0a941decd3cac67925ea3310873af60ab3 (main, TPM 2.0 v1.83)
  external/wolfssl  9c87f979a7f1d3a6d786b260653d566c1d31a1c4 (submodule)
tf-a              upstream 808ea37123928aa73b0e240559297e84e59463bd + patches/tf-a/ (36 patches)
rmm               upstream 2daea41fca407d18a9e56e8e64482c1912972504 (no patches)
tf-a-tests        upstream 272b8ce49111b6e7ac730faff726d2d057db4617 + patches/tf-a-tests/ (3 patches)
edk2-platforms    RD-INFRA-2025.07.03 + patches/edk2-platforms/    (4 patches)
build-scripts     RD-INFRA-2025.07.03 + patches/build-scripts/     (5 patches)
container-scripts RD-INFRA-2024.12.20 + patches/container-scripts/ (2 patches)
tf-m              RD-INFRA-2025.07.03 + patches/tf-m/              (1 patch)
```

tf-a is upstream TF-A (`git.trustedfirmware.org/TF-A/trusted-firmware-a`,
`integration` on 2026-12-01) with its submodules. The upstream FIRME
reference code (the attestation service with RD-V3's RSE backend) is in that
version. rmm is upstream TF-RMM `main`, which needs no RMM-EL3 compatibility
mode (`RMM_V1_COMPAT`). tf-a-tests is upstream `master` with the three
RD-INFRA-2024.12.20 commits for RD-V3 (build fixes and the RD-V3 test
exclusions). The tf-a series has four parts:

| Patches   | Origin                          | Content                                                                                                                                                                                                                                                                                                           |
| --------- | ------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 0001–0009 | RD-INFRA fork, cherry-picked    | RD-V3 commits upstream lacks: SMMUv3, BL31 size and stack, graceful reset, CPER buffer range, RSE comms embed protocol with RME, PCIe layout from SDS, GPC on the PCIe SMMUs                                                                                                                                      |
| 0010–0012 | this PoC, for the upstream base | BL31 translation tables on every RD-V3 variant, revert of the switch to SFCP for the AP to RSE calls, blocking MHU wait between the transfers of a reply                                                                                                                                                          |
| 0013–0027 | this PoC, DRTM                  | SMMU save and restore, DRTM fixes, PCR hooks, EL3 fTPM, SiP SMC, RD-V3 DRTM support, NS DRAM in the DRTM address map, DEN0113 event data, DCE, debug/lifecycle and unused-bank measurements                                                                                                                       |
| 0028–0032 | this PoC, FIRME attestation     | FIRME attestation service enabled on RD-V3 with `ENABLE_RMM=1`, EK certificate provisioning in the EL3 fTPM, RD-V3 carveout for the `RMM_RESERVE_MEMORY` SMC, `CPTR_EL3.TTA` in `SMCCC_ARCH_FEATURE_AVAILABILITY`, the RMM platform token fetched whole from the RSE and returned in hunks (upstream TF-RMM boot) |
| 0033      | this PoC, DRTM evidence         | `DRTM_PRINT_EVENT_LOG`: the DRTM Event Log of each launch printed on the secure UART for the verifier                                                                                                                                                                                                             |
| 0034      | this PoC, FIRME attestation     | rdv3: an OP_CONFLICT retry of `PAT_GET` (RSE request pending) redoes the RSE call with the challenge of the request instead of an empty one                                                                                                                                                                       |
| 0035      | this PoC, EK and AK binding     | fTPM: `ftpm_ek_public_sha256()`, and a restricted ECDSA P-384 AK, persistent at `0x81010100`, with `ftpm_ak_public_sha256()`; rdv3: BL31 extends RSE slots 15 (`FTPM_EK`) and 16 (`FTPM_AK`) with their SHA-256 and locks them, so every platform token binds the EK and the AK without credential activation     |
| 0036      | this PoC, EK stability          | rdv3: the fTPM endorsement seed is HKDF-SHA256 of the RSE HUK (`rse_huk_derive()`, label `TF-A RD-V3 EL3 fTPM EPS v1`), so the EK and the AK are the same on every boot                                                                                                                                           |

Each fork patch names its RD-INFRA-2025.07.03 commit in its message. The
SFCP revert is needed because the RD-INFRA RSE speaks only the RSE comms
protocol. The MHU patch fixes the realm attestation key request of the
RMM, which failed with `mhu_receive_data err=-6`. With the platform token
patch, BL31 waits for the whole token, and the RMM prints no error for each
retry while the RSE signs it. build-scripts patch 0003 adapts the scripts to
upstream TF-A, TF-RMM and tf-a-tests (output paths, tool paths, mbedTLS
from TF-A's `contrib/mbed-tls`, `ENABLE_FEAT_RME` and `ENABLE_RMM`, the RMM
built with `RMM_EL3_COMPAT_RESERVE_MEM=OFF` so that its memory, including
the 16MB granule tracking array, comes from the TF-A carveout, upstream
TF-A option names for the tf-a-tests build, `PLAT_TFTF_TESTS`), and 0004
signs the EK certificate with the drtm-poc test CA. 0005 builds TF-A with
`DRTM_PRINT_EVENT_LOG=1` when DRTM is enabled (`PLAT_DRTM_PRINT_EVENT_LOG=0`
to disable). The container-scripts patches clone
dtc over HTTPS (`git://git.kernel.org` is often blocked) and install
`pyelftools`, which upstream TF-RMM needs to build its EL0 apps. The tf-m
patch lets the AP use the RSE crypto service's key derivation from the HUK,
which TF-A 0036 needs (RD-V3 RSE only).

The patch series are `git format-patch` output on top of the revisions the
RD-V3 DRTM manifest pins. In a repo checkout that also has `drtm-poc` and
`ms-tpm-20-ref` (top level, next to `tf-a`), apply them with:

```sh
drtm-poc/scripts/apply-patches.sh        # git am onto a local rdv3-drtm-poc branch
drtm-poc/scripts/apply-patches.sh -c     # check only (temporary worktrees)
drtm-poc/scripts/apply-patches.sh -n     # working trees only, no commits
```

Patches whose subject is already in the branch history are skipped, so it
can be run again after `repo sync`. The repositories must not have
uncommitted changes. Without a git identity, the committer is set to
`drtm-poc` (`GIT_COMMITTER_NAME`/`GIT_COMMITTER_EMAIL` override it).

To refresh a series after changing a repository, commit on the
`rdv3-drtm-poc` branch and run e.g.
`git -C tf-a format-patch -o ../drtm-poc/patches/tf-a <pinned commit>`
(remove the old files first).

Without repo:

```sh
git clone https://github.com/microsoft/ms-tpm-20-ref
git -C ms-tpm-20-ref checkout ee21db0a941decd3cac67925ea3310873af60ab3
git -C ms-tpm-20-ref submodule update --init external/wolfssl
```

### Build (in the rdinfra container)

```sh
PLAT_ENABLE_EL3_FTPM=1 ./build-scripts/build-test-uefi.sh -p rdv3 all
```

This passes `NRD_EL3_FTPM=1` to TF-A and `-D EDK2_ENABLE_EL3_FTPM=TRUE`
to EDK2. On the EDK2 side that adds:

* the TPM2 ACPI table and an `MSFT0101` device (`TPM0`) for the OS,
* `Tpm2DeviceLibCrbSmc` (SgiPkg), the TPM2 device library for the CRB/SMC
  interface, and the CRB pages in the PEI/DXE MMU map,
* the TCG2 stack (`SgiPkg/El3Ftpm.dsc.inc`): El3FtpmConfigPei (TPM 2.0
  device selection, replaces Tcg2ConfigPei which defaults to TPM 1.2), Tcg2Pei
  (TPM2_Startup, firmware measurements), Tcg2Dxe (EFI_TCG2_PROTOCOL, event
  log handed to Linux) and Tcg2ConfigDxe (Device Manager > TCG2
  Configuration).

`PcdTpm2HashMask` is `0x6` (SHA256/SHA384) and only those hash instances
are linked: the fTPM supports SHA-1 too but only allocates SHA-256 and SHA-384
(the ms-tpm-20-ref default since v1.83). With `0x7` Tcg2Pei keeps the SHA-1
bit (it only drops algorithms the TPM does not support), so every event is
also hashed with SHA-1 and that digest is dropped with "Event log has HashAlg
unsupported by PCR bank (0x4)". Do not change the PCR banks in the TCG2 menu: Tcg2Pei would
reallocate them and reset, and with volatile TPM state that loops forever.
Measured boot: `DxeTpm2MeasureBootLib` in SecurityStubDxe measures loaded
PE/COFF images (PCR 2/4) and the GPT (PCR 5); `DxeTpmMeasurementLib`
lets other DXE drivers log measurements. TCG2 physical presence requests
from the TCG2 menu are not processed (ArmPkg PlatformBootManagerLib does not
call Tcg2PhysicalPresenceLibProcessRequest).

### Test

No kernel rebuild is needed: the Debian 6.12 kernel has `CONFIG_TCG_CRB=y`.

* Secure UART: `fTPM: initialising, CRB at 0xf7400000` and
  `fTPM: ready (PoC, volatile NV)` during BL31 setup.
* Linux: `/dev/tpm0` and `/dev/tpmrm0`;

---

# DRTM (TF-A BL31)

`PLAT_ENABLE_DRTM=1` builds TF-A with `DRTM_SUPPORT=1` (experimental in TF-A).
Use it together with `PLAT_ENABLE_EL3_FTPM=1`:

```sh
PLAT_ENABLE_EL3_FTPM=1 PLAT_ENABLE_DRTM=1 ./build-scripts/build-test-uefi.sh -p rdv3 all
```

RD-V3 platform hooks (`plat/arm/board/neoverse_rd/platform/rdv3/rdv3_drtm.c`):

* address map: DLME/arguments must be in NS DRAM1 (`0x80000000`-`0xF4000000`)
  or DRAM2 (`0x8080000000`, 6 GB); the DRTM address map is the BL31 mmap
  plus NS DRAM1 and DRAM2 as normal write-back memory;
* DMA protection: complete protection only, over the four PCIe IO
  virtualization SMMUs (`0x280000000 + n * 0x8000000`). PoC: the FVP RoS
  virtio-mmio devices are not behind an SMMU and are not reported;
* TPM features: firmware hashing with the Event Log algorithm. With
  `NRD_EL3_FTPM=1` it defaults to SHA-384 (`MBOOT_TPM_HASH_ALG ?= sha384`,
  DEN0113 R48000: SHA-384 is required when the TPM implements it); override
  with `MBOOT_TPM_HASH_ALG=sha256`. The DRTM Event Log buffer is 2 KB;
* errors: kept in RAM (lost on cold boot). Upstream TF-A ends DRTM
  remediation with a panic.

fTPM wiring: the DRTM core calls two new weak hooks
(`plat_drtm_tpm_reset_pcrs`, `plat_drtm_tpm_extend`). On RD-V3:

* reset: `TPM2_PCR_Reset` is never allowed at locality 4 for the DRTM PCRs
  (`TPM_RC_LOCALITY`, 0x907). The TCG model resets them with the locality 4
  `_TPM_Hash_Start`/`_TPM_Hash_End` sequence, so BL31 calls the fTPM
  directly (`ftpm_drtm_reset_pcrs()`, i.e. what `_TPM_Hash_End()` does
  before its extend: `PCRResetDynamics()`, PCR 17-22 to zero);
* extend: every DRTM Event Log digest is extended at locality 4 into the
  bank of its algorithm (`ftpm_drtm_extend()`). The DRTM Event Log has one
  algorithm, the firmware hash algorithm advertised in the DRTM TPM features
  (`plat_drtm_get_tpm_features()`, SHA-384 on RD-V3). The launch fails if
  that bank is not allocated. That bank of PCR 17/18 equals a replay of the
  DRTM Event Log from zero; the other banks stay at zero after the reset. The
  OS at locality 0 can neither reset nor extend them.

Expected on the secure UART after a dynamic launch:
`DRTM: fTPM PCR17-22 reset (D-CRTM, locality 4)`, then, with
`DRTM_PRINT_EVENT_LOG=1` (the build-scripts default with DRTM), the Event Log
of the launch as hex between `-----BEGIN DRTM EVENT LOG-----` and
`-----END DRTM EVENT LOG-----` (`verify-drtm-evidence.py event-log`).


---

# FIRME attestation with DRTM evidence

FIRME (Arm DEN0149) is a standard SMC service of TF-A (FIDs `0xC4000400`
onwards). Its attestation service returns the platform attestation token
(PAT) with `FIRME_ATTEST_PAT_GET`. On RD-V3, the token comes from the RSE: the
CCA platform token, signed by the RSE initial attestation key (IAK), with the
caller's challenge as its nonce (claim 10) and the measured boot software
components (claim 2399: RSE, AP BL1/BL2, BL31, RMM, ...). The Non-secure
instance of the service uses `rse_initial_attest_get_token()`, the Realm
instance the delegated attestation.

The PAT vouches for the firmware, but not for what the DRTM launched. The
DRTM measurements are in PCR 17/18 (SHA-384 bank) of the EL3 fTPM. The
evidence binds both:

```text
verifier nonce N
  -> TPM2_Quote(PCR 17/18, qualifying data N), signed by the AK
       AK certified by the EK (credential activation)
       EK certified by the EK CA (EK certificate in NV 0x01C00016, by BL31)
  -> FIRME_ATTEST_PAT_GET(challenge = SHA-384(quote.msg || quote.sig))
       signed by the RSE IAK; software components include BL31, which
       implements the DRTM service (DCE) and the fTPM, and FTPM_EK, the
       EK that BL31 measured into the RSE at boot
```

The verifier then:

1. checks the EK certificate against the EK CA and that it certifies the
   EK the guest created with `tpm2_createek -G ecc384`;
2. makes a credential for the AK name with the EK, and checks that the guest
   recovered the secret (`TPM2_ActivateCredential`): the AK is in the same
   TPM;
3. checks the quote signature (AK), its nonce and the quoted PCR values;
4. replays the DRTM Event Log against the quoted PCR 17/18;
5. checks that the PAT nonce is the hash of the quote, its IAK signature,
   that its `FTPM_EK` component is the EK of `ek.pub` and the reference
   values of its software components.

### Firmware AK (TF-A 0035)

The credential activation needs a round trip with the verifier between the
keys and the quote, which a background-check verifier (Veraison, OSFV's FIRME
attestation tests) has no room for, and an AK the guest creates is new on
every boot (it is not a primary key). BL31 therefore also creates the AK at
boot, after the EK certificate:

* `TPM2_CreatePrimary` in the endorsement hierarchy: ECC NIST P-384,
  SHA-384 name, ECDSA-SHA384, fixedTPM, fixedParent, sensitiveDataOrigin,
  userWithAuth, restricted and sign, empty auth and policy;
* `TPM2_EvictControl` (owner auth, still empty then) to the persistent handle
  `0x81010100` (`FTPM_AK_HANDLE`) of the owner range: platform auth may only
  make platform hierarchy objects persistent. The OS can evict the AK, but
  cannot put another key there that slot 16 vouches for;
* RSE slot 16 extended with SHA-256(AK `TPMT_PUBLIC`) and locked, reported
  as the `FTPM_AK` software component (secure UART:
  `fTPM: FTPM_AK measured into RSE slot 16`).

The guest quotes with that AK (`firme-tpm-evidence.sh fw-keys` or
`evidence`), and the verifier checks that the token's `FTPM_AK` component
measures the AK of `ak.pub`, a restricted signing key, which the TPM only
lets sign TPM-generated structures such as the quote. The token alone then
binds the quote to the platform, and the IAK is the only trust anchor. The
RSE runtime has to let the AP extend slot 16, as it does slot 15.

The quote is the same evidence a discrete TPM would give. The PAT adds that
the fTPM and the DRTM service run in the BL31 the RSE measured, which is
what makes the EL3 fTPM trustworthy. The PAT is fresh because the quote it
is bound to carries the verifier nonce.

The challenge alone only shows that the PAT was made after the quote, not
that both come from the same platform: a quote of one machine could be
passed to `PAT_GET` on another. The `FTPM_EK` component closes that: BL31
creates the EK at boot, extends RSE measurement slot 15 with
SHA-256(EK `TPMT_PUBLIC`) and locks it (secure UART:
`fTPM: FTPM_EK measured into RSE slot 15`). The token reports the slot
as SHA-256(32 zero bytes || that digest), the RSE extend of an empty slot.
With the IAK signature verified, the EK is bound to the platform by the RSE,
the AK to the EK by the credential activation, and the quote to the AK: the
EK certificate and its CA are no longer needed for that link.

### Endorsement seed (TF-A 0036, TF-M 0001)

The fTPM state is in RAM, so the TPM is manufactured on every cold boot. With
a random Endorsement Primary Seed (EPS) the EK, and the AK, a primary of the
endorsement hierarchy, would change on every boot, which a TPM's EK should
not (on the FVP the random source, RNDR, happens to repeat on every run).
ms-tpm-20-ref takes the EPS from `_plat__GetEPS()` when built with
`USE_PLATFORM_EPS`, which the fTPM is; the platform gives the seed with
`ftpm_set_eps()` before `ftpm_init()`, and without one the seed is random.

On RD-V3, BL31 brings the AP-RSE comms up before the fTPM and derives the 64
byte EPS from the RSE hardware unique key (HUK) with the RSE crypto service:
HKDF-SHA256 of the HUK with the info `TF-A RD-V3 EL3 fTPM EPS v1`
(`rse_huk_derive()`, `lib/psa/rse_key_derivation.c`). The RSE derives a
subkey of the HUK for the caller's client ID before any derivation, so the
seed is unique to the device and to the AP, the same on every boot, and
never the key an RSE partition derives. The RD-INFRA RSE only lets the AP
export public keys from the crypto service: TF-M patch 0001 also allows the
key derivation functions, with the HUK as the only input key. The secure
UART then shows `fTPM: endorsement seed from the platform (same EK on every
boot)`; with an RSE without the patch, the derivation fails (`fTPM: cannot
derive the endorsement seed from the RSE HUK`) and the fTPM falls back to
`fTPM: random endorsement seed`.

The EK and the AK then change only with the HUK (another device, or another
FVP OTP), the label, or the key templates. The storage and platform seeds
stay random, so the SRK still changes on every boot. A new RSE runtime
changes the RSE measurements in the platform token, not the HUK, so the IAK
stays.

This follows the NVIDIA model of a platform token plus a tenant token (launch
measurements, signed by a key whose hash is in the platform token), with a
TPM quote in place of the tenant token. The DRTM measurements could instead
be Realm Extensible Measurements (CCA token claim 44239), but those are in
the RMM-signed Realm token and need a Realm; here the launch is in the
Normal world.

## EK certificate (BL31)

With `FTPM_EK_CA_KEY` and `FTPM_EK_CA_CERT` (set by build-scripts with
`PLAT_ENABLE_EL3_FTPM=1`, from `keys/`), BL31 does, after manufacturing the
fTPM on every cold boot:

* `TPM2_Startup(CLEAR)`;
* `TPM2_CreatePrimary` of the EK with TCG EK Credential Profile 2.5 template
  H-3 (ECC NIST P-384, SHA-384, AES-256-CFB, PolicyB), the template of
  `tpm2_createek -G ecc384`;
* an X.509 v3 EK certificate: empty subject, critical subjectAltName with
  the TPM manufacturer, model and firmware version, keyUsage keyAgreement,
  extKeyUsage `tcg-kp-EKCertificate`, authorityKeyIdentifier of the CA,
  serial number from the hash of the EK;
* the signature with the CA key, loaded with `TPM2_LoadExternal` into the
  NULL hierarchy and used with `TPM2_Sign` (the fTPM's wolfCrypt has no ECC
  signing or ASN.1 of its own);
* `TPM2_NV_DefineSpace` (platform hierarchy, `0x01C00016`, the ECC NIST
  P-384 EK certificate index), `TPM2_NV_Write`, `TPM2_NV_WriteLock`;
* `TPM2_Shutdown(CLEAR)` and `_TPM_Init`, so EDK2 still finds an unstarted
  TPM.

The secure UART then shows
`fTPM: EK certificate (ECC P-384) in NV index 0x1c00016, <n> bytes`.
A failure is logged and leaves the fTPM without a certificate.

The EK is the same on every boot (its seed comes from the RSE HUK, see
[Endorsement seed](#endorsement-seed-tf-a-0036-tf-m-0001)); the certificate is
signed again on every boot. The trust is in the CA, not in a known EK.
The CA private key is in the BL31 image, so anyone with the image can issue
EK certificates. The EK binding does not depend on it: the `FTPM_EK`
component of the platform token, signed with the RSE IAK, names the EK of
this platform (TF-A patch 0035).

Create a new test CA with `scripts/gen-ek-ca.sh <dir>` and build with
`PLAT_FTPM_EK_CA_DIR=<dir>`.

## Guest and verifier

The FVP guest has no network (the model scripts only add one with a TAP
bridge). Add tpm2-tools and the current guest scripts to the image offline,
with the FVP stopped (needs docker and debugfs, no root):

```sh
scripts/add-guest-tools.sh <debian.raw>                # tpm2-tools + deps, scripts
SCRIPTS_ONLY=1 scripts/add-guest-tools.sh <debian.raw> # scripts only
```

apt resolves `tpm2-tools`, `libtss2-tcti-device0t64` and `xxd` (for the OSFV
tests) for arm64 against the dpkg status of the image in a `debian:trixie`
container, so only the missing packages go to `/root/drtm-poc/debs`. In the guest:
`dpkg -i /root/drtm-poc/debs/*.deb`.

Files go to the guest by pasting the output of
`verify-drtm-evidence.py paste <file>...` (`base64 -d` here-documents) into
its console, and come back with `firme-tpm-evidence.sh export <dir>`, which
prints the evidence as base64 on the UART; `verify-drtm-evidence.py import`
takes the last such block from the UART log the model scripts save
(`model-scripts/rdinfra/platforms/rdv3/rdv3/refinfra-*-uart-0-nsec_*.txt`).

Guest (`/root/drtm-poc/firme-tpm-evidence.sh`), after the DRTM launch
(`DRTM: launch completed` in the kernel log), with the credential activation
(any firmware):

```sh
cd /root/drtm-poc
./firme-tpm-evidence.sh keys ev                     # EK, EK certificate, AK
./firme-tpm-evidence.sh export ev                   # -> host
# paste cred.bin and nonce.bin from the host
./firme-tpm-evidence.sh activate ev cred.bin        # -> ev/secret.bin
./firme-tpm-evidence.sh quote ev nonce.bin          # quote of sha384:17,18
                                                    # + ev/drtm-event-log.bin
./firme-tpm-evidence.sh pat ev                      # PAT_GET -> ev/pat.cbor
./firme-tpm-evidence.sh export ev                   # -> host
```

or with the firmware AK (TF-A 0035), in one step for one nonce:

```sh
./firme-tpm-evidence.sh evidence ev nonce.bin       # fw-keys + quote + pat
./firme-tpm-evidence.sh export ev                   # -> host
```

`quote` copies the DRTM event log from
`/sys/kernel/security/drtm/binary_event_log` and `pat` gets the platform
token through configfs-tsm (`/sys/kernel/config/tsm/report`, provider
`arm_firme`); both need the kernel patches `0020` and `0021` (see the kernel
DRTM section).

Verifier (host, python3-cryptography and tpm2-tools;
`scripts/verify-drtm-evidence.py`):

```sh
LOGS=model-scripts/rdinfra/platforms/rdv3/rdv3
LOG=$(ls -t $LOGS/refinfra-*-uart-0-nsec_*.txt | head -1)
SEC=$(ls -t $LOGS/refinfra-*-uart-0-sec_*.txt | head -1)
verify-drtm-evidence.py import "$LOG" ev
verify-drtm-evidence.py make-credential ev keys/ek-ca.crt cred.bin secret.bin
verify-drtm-evidence.py nonce nonce.bin
verify-drtm-evidence.py paste cred.bin nonce.bin    # -> guest console
# after activate, quote and export in the guest:
verify-drtm-evidence.py import "$LOG" ev
verify-drtm-evidence.py verify ev nonce.bin --ca keys/ek-ca.crt \
        --secret secret.bin \
        --iak cpak.pem [--ref-component SECURE_RT_EL3=<hex>]
```

With the firmware AK (`ev/ak.handle`), leave out `--secret`: verify checks
the token's `FTPM_AK` component instead, and fails when the token has none.

IAK: the RSE signs the token (ES384) with its CPAK, derived at boot from the
GUK and the boot state, so there is no key file in the firmware. Derive the
public key with the BL1_2 hash of the TF-M build that runs on the FVP:

```sh
verify-drtm-evidence.py cpak tf-m/cmake_build/rdv3/0/bin/bl1_2_padded_hash.bin \
        cpak.pem --pat ev/pat.cbor
```

It follows the RSE runtime: boot state SHA-256(TP mode || LCS ||
reprovisioning bits || BL1_2 hash), seed = CMAC KDF with K0 of the GUK
(`cc3xx_lowlevel_kdf_cmac`, label `BL1_CPAK_SEED_DERIVATION`), key =
HKDF-SHA256 of the seed into a P-384 key the PSA way. Defaults: the RSE dummy
CM provisioning GUK (`--guk`), TP mode TCI, LCS 3 (secured), reprovisioning
bits 0. `--pat` checks the `instance id` claim, `0x01 || SHA-256(COSE_Key of
the IAK)`, before any signature check. The `cpak_public.pem` from the TF-M
build does not match: its `cpak_generator` hashes the LCS before the TP mode
and has no K0 step, unlike the runtime. `verify --iak` checks the signature
and the instance id.

verify replays `ev/drtm-event-log.bin`, the log from the kernel. The log BL31
prints on the secure UART is the same; with a kernel without patch `0020` take
that one: `verify-drtm-evidence.py event-log "$SEC" drtm-event-log.bin` and
`verify ... --event-log drtm-event-log.bin`.

Open points:

* the guest flow passes on the FVP (EL3 fTPM, Debian 13 guest with
  tpm2-tools 5.7, kernel patches `0020` and `0021`): EK certificate, credential
  activation, quote of sha384:17,18, replay of the kernel's DRTM event log
  and the PAT bound to the quote, signed by the CPAK from
  `verify-drtm-evidence.py cpak`. TFTF tests the Non-secure `PAT_GET`:
  `PLAT_TFTF_TESTS=firme-service ./build-scripts/build-test-tf-a-tests.sh -p rdv3 all`;
* OSFV's `firme-attestation` tests (`arm-rdv3-fvp-drtm` platform config, see
  [7. Run the FIRME attestation tests
  (OSFV)](#7-run-the-firme-attestation-tests-osfv)) use the firmware AK with
  the `firme-rdv3` Veraison scheme (`veraison-schemes`), references from the
  first boot (trust on first use), and check the `FTPM_EK` and `FTPM_AK` bindings (TF-A 0035)
  across a restart of the model; the `DLME_EP` event data holds an
  address, so if it differs from boot to boot, the quoted PCR 18 does too and
  the PCR digest reference of one boot does not hold for the next;
* reference values: verify checks the evidence for consistency; the
  expected DRTM event digests and PAT software components of a known-good
  build (`--ref-pcr`, `--ref-component`) are not generated yet;
* all roots are test keys: EK CA, the RSE dummy GUK (so the CPAK), TCI
  mode.

---

# Debian 13 kernel rebuilt from Debian sources

`scripts/build-debian-kernel.sh` rebuilds the kernel image of
`linux-image-6.12.107+deb13-arm64` (Debian 6.12.107-1) in a `debian:trixie`
container: Debian source package with all Debian patches, the installed
`/boot/config-6.12.107+deb13-arm64`, Debian's `aarch64-linux-gnu-gcc-14`,
`KERNELRELEASE=6.12.107+deb13-arm64`. Only the Image is built; the installed
modules and initrd are reused.

```sh
scripts/extract-debian-kernel-cert.sh <debian vmlinuz> <work>/debian-builtin-certs.pem
scripts/build-debian-kernel.sh <work> <debian config> [patch-dir]
```

* The installed modules are signed with the Debian build-time key; its
  certificate (extracted from the Debian vmlinuz) is built into the rebuilt
  kernel, so signatures still verify.
* Check: all 11880 vmlinux exports have the same CRCs as Debian's
  `Module.symvers` (`linux-headers-6.12.107+deb13-arm64`).
* The only config differences to the installed config are the entries Debian
  strips from it (`BUILD_SALT`, `MODULE_SIG_ALL`, `MODULE_SIG_KEY`,
  `SYSTEM_TRUSTED_KEYS`).
* `patch-dir` applies extra patches (e.g. DRTM) on top; keep them free of
  changes to exported symbols or structures used by modules.

Install in the guest with `guest/install-rebuilt-kernel.sh` (adds a
`6.12.107+deb13-arm64.rebuilt` GRUB entry and boots it once).

---

# Kernel DRTM (NVIDIA arm64_drtm series, backported to Debian 6.12)

Source: https://github.com/jgunthorpe/linux/commits/arm64_drtm (16 patches
on Linux 7.3-rc2: EFI stub DRTM launch, `drtm_entry` DLME entry point,
UNPROTECT_MEMORY). Backport in `kernel/drtm-patches/` (apply on top of the
Debian 6.12.107-1 source):

* zboot parts dropped (patch 06, zboot hunks of 07 and 10): Debian arm64 is
  a plain `Image`;
* 6.12 context fixes (`screen_info`, linker script), missing helpers
  (`BIT_U32/U64`, `efi_pool` cleanup, `TPM_ALG_*`), binutils 2.44 linker
  script syntax (`sym = .;`, `;` after in-section `ASSERT`);
* RD-V3: accept DRTM interface 1.0, as reported by TF-A (its DRTM service
  already handles revision 2 parameters, the FEATURES encodings and launch
  features the stub uses).
* `0020`: the DRTM event log from the DLME data. The DCE writes the DLME
  data right after the image (`__drtm_dlme_start`), which memblock does not
  cover; it is reserved right after `efi_init()`, the event log is copied out
  in a late initcall and exposed as
  `/sys/kernel/security/drtm/binary_event_log` (TCG2 crypto agile format,
  like `binary_bios_measurements`);
* `0021`: `arm-firme` (`CONFIG_ARM_FIRME_ATTEST`), a configfs-tsm report
  provider for `FIRME_ATTEST_PAT_GET` (DEN0149, SMC 0xC4000408): the inblob
  is the 32/48/64 byte challenge, the outblob the CBOR Platform Attestation
  Token, read in shared buffer hunks (BUSY/OP_CONFLICT retried). Modelled on
  the NVIDIA FIRME driver in NV-Kernels (which uses SiP FIDs). The shared
  buffer is allocated below 4 GiB: BL31 maps it flat and the RD-V3 BL31
  address space is 64 GiB, while the second DRAM bank is at `0x8080000000`
  (`PAT_GET` failed with -2, secure UART
  `mmap_add_dynamic_region failed rc=-34`).

Build: `ARM64_DRTM=y ARM_FIRME_ATTEST=y` on top of the Debian config, default
policy `auto` (`drtm=off|auto|enforce` overrides). `ARM_FIRME_ATTEST` selects
`TSM_REPORTS` and makes `CONFIGFS_FS` built in (a module in Debian; the
exports and CRCs stay the same and modprobe sees it as built in). The build
script applies each patch of the directory once and lists them in
`.extra-patches-applied`, so new patches go on an already built tree.

```sh
SRC=linux-drtm EXTRA_CONFIG="ARM64_DRTM=y EFI_STUB_DRTM_DEFAULT_OFF=n EFI_STUB_DRTM_DEFAULT_AUTO=y ARM_FIRME_ATTEST=y" \
	OUT_SUFFIX=.drtm scripts/build-debian-kernel.sh <work> <debian config>
```

Install in the guest: `install-rebuilt-kernel.sh /root/drtm-poc/vmlinuz-6.12.107+deb13-arm64.drtm drtm`.
Firmware: `PLAT_ENABLE_EL3_FTPM=1 PLAT_ENABLE_DRTM=1`.

Expected: UEFI console `EFI stub: DRTM: interface version 1.0`; secure UART
`DRTM service handler: dynamic launch` and
`DRTM: fTPM PCR17-22 reset (D-CRTM, locality 4)`; kernel
`DRTM: event log of N bytes in securityfs drtm/binary_event_log`,
`arm-firme: attestation service 1.0, PAT_GET ...` and `DRTM: launch completed`;
PCR 17/18 (sha384) in `/sys/class/tpm/tpm0/pcr-sha384/17` and `18` no
longer all `FF`/`00`.

DMA protection undo: upstream `drtm_dma_prot_disengage()` always entered
remediation ("cannot undo PROTECT_MEM_ALL SMMU config"), so any launch
failure after DMA protection was engaged reset the platform. It now saves
each SMMU's `SMMU_GBPA` and `SMMU_CR0.SMMUEN` before setting abort-all and
restores them on failure (`smmuv3_ns_save/restore_abort_state()`), so the
launch returns the error to the caller (with `drtm=auto` the stub then boots
normally). Remediation is only entered if the restore itself fails.

DLME image mapping: `drtm_take_measurements()` maps the DLME image from its
PA rounded down to 2 MB. The image start is usually only 64 KB aligned
(Linux `_stext`); mapping it at the 2 MB aligned VA chosen by
`mmap_add_dynamic_region_alloc_va()` forced 4 KB pages for the whole image
(one level 3 table per 2 MB, ~19 tables for the Debian kernel) and failed
with `-ENOMEM`. With congruent VA/PA, 2 MB blocks are used and only the ends
need level 3 tables.

DEN0113 tables: the protected regions for complete DMA protection are one
region at address 0 with type 0 and the maximum size, `0x000FFFFFFFFFFFFF`
(R45160, R314110), as upstream TF-A emits since 4575960b0. The address map
gets NS DRAM1 and DRAM2 as type 1 write-back through the platform hook
`plat_drtm_get_extra_addr_map()` (R314100). Upstream lists only the BL31
mmap, which leaves the NS DRAM out. Upstream coalesces adjacent regions
(R314120, 348ba1ee5). The entries from the BL31 mmap still break DEN0113:
normal memory there is type 0 without cacheability, including Root and Realm
memory such as the GPT tables. Only chip 0's DRAM is in the map.

---

# One-shot: Debian image with the DRTM kernel

`scripts/build-drtm-debian-image.sh [work-dir]` runs all of the steps above in
one go, without root (the image is edited with `debugfs -w`):

1. downloads the Debian 13 nocloud arm64 image and verifies it against
   SHA512SUMS. `IMAGE_VERSION` selects the build: the default `20260914-2601`
   ships 6.12.107+deb13-arm64, and `latest` ships a newer 6.12.y on which the
   patches may need a refresh;
2. reads the kernel release from `/boot/config-*` and the Debian source
   version from the dpkg status, and dumps the config and vmlinuz;
3. extracts the module signing certificate from vmlinuz;
4. downloads the Debian source package from deb.debian.org, then the
   security archive, then snapshot.debian.org;
5. applies `kernel/drtm-patches` and rebuilds the Image with `ARM64_DRTM=y`
   and `ARM_FIRME_ATTEST=y` (`build-debian-kernel.sh`);
6. checks the exported symbol CRCs against `Module.symvers` from the matching
   `linux-headers` package;
7. writes the kernel and the guest scripts to `/root/drtm-poc` in the image.
   `INSTALL=default` also replaces `/boot/vmlinuz-<krel>` and keeps the Debian
   kernel as `/boot/vmlinuz-<krel>.debian`;
8. preseeds the first boot (`scripts/configure-image.sh`). The nocloud image
   has a locked root account, and on its first boot systemd-firstboot prompts
   for the keymap, timezone and root password. The script sets the root
   password (`ROOT_PASSWORD`, default `debian`) and, if they are missing, the
   keymap (`KEYMAP`, default `us`) and the timezone (`TIMEZONE`, default
   `Etc/UTC`), so nothing is asked. `ROOT_PASSWORD=` leaves the account locked.
   It also sets the GRUB menu timeout to `GRUB_TIMEOUT` (default 0; the FVP
   counts the image's 5 s far slower than real time), in `grub.cfg` and in
   `/etc/default/grub` and its drop-ins; `GRUB_TIMEOUT=` leaves it.
   `configure-image.sh <image.raw>` also works on its own, on any Debian cloud
   raw image.

Both scripts edit the image with `debugfs`, which ignores the ext4 journal. If
the image was not shut down cleanly (for example, the FVP was killed after a
boot), the kernel would replay the journal over those edits on the next boot
and corrupt the file system ("EXT4-fs error ... deleted inode referenced").
The scripts therefore check the root file system first. If it needs journal
recovery, or has errors, it is repaired with `e2fsck -p` in a temporary copy
next to the image (it needs up to 3 GB of free space) and written back. If
`e2fsck -p` cannot repair it, the image is left unchanged; use a fresh image
(delete it and the script downloads it again) or run `e2fsck -f` on it by
hand.

```sh
scripts/build-drtm-debian-image.sh drtm-image
# guest: /root/drtm-poc/install-rebuilt-kernel.sh /root/drtm-poc/vmlinuz-6.12.107+deb13-arm64.drtm drtm
```

Other options: `IMAGE=<raw>` (use an existing image), `PATCHES=` (plain
rebuild), `EXTRA_CONFIG`, `OUT_SUFFIX`, `JOBS`, `SKIP_CRC_CHECK=1`.

Use a work directory on a local file system: the kernel build creates about
80k files, which can exhaust the host file handles of a virtiofs/9p share
("Too many open files in system").
