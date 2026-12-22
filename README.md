# RD-V3 FVP: DRTM PoC with a TPM secure partition

The TPM is the Trusted Services firmware TPM, a secure partition at S-EL0
under the Hafnium SPMC (S-EL2). The OS and TF-A reach it through the CRB
interface over FF-A (Arm DEN0138). TF-A provides the DRTM service and makes
the D-CRTM measurements at locality 4, which only BL31 may use. The Debian
kernel is rebuilt with the DRTM launch support and the CRB over FF-A driver.
TF-A, TF-RMM and tf-a-tests are upstream versions with the FIRME (DEN0149)
services. The fTPM has an EK certificate, so a TPM quote of the DRTM PCRs can
be bound to the RSE platform attestation token from `FIRME_ATTEST_PAT_GET`;
see [FIRME attestation with DRTM evidence](#firme-attestation-with-drtm-evidence).

## Licensing

- Files written for this repository (scripts, documentation, guest helpers)
  are under BSD-3-Clause; see `LICENSE`.
- Each patch keeps the license of the project it modifies:
  - `patches/tf-a/`: BSD-3-Clause (Trusted Firmware-A)
  - `patches/edk2/`, `patches/edk2-platforms/`: BSD-2-Clause-Patent (EDK2)
  - `patches/tf-a-tests/`: BSD-3-Clause (TF-A Tests)
  - `patches/tf-m/`: BSD-3-Clause (Trusted Firmware-M)
  - `patches/hafnium/`: BSD-3-Clause (Hafnium)
  - `patches/build-scripts/`, `patches/container-scripts/`: the license of
    Arm's reference-design scripts
  - `kernel/drtm-patches/`, `kernel/drtm-patches-7.0/`: GPL-2.0-only (Linux kernel)
- The kernel configuration and Debian certificates under `kernel/` come
  from Debian and keep their original terms.
- `patches/trusted-services/`: BSD-3-Clause (Trusted Services). The TPM SP
  is built from Trusted Services with `ms-tpm-20-ref` (BSD-2-Clause) and
  Mbed TLS (Apache-2.0), which Trusted Services fetches itself. No GPL code
  is linked into the firmware: the earlier EL3 fTPM used ms-tpm-20-ref's
  wolfSSL backend, which is GPL or commercial.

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
place of the RD-INFRA forks, plus this repository (`drtm-poc`), upstream
Trusted Services (`trusted-services`), and for the attestation tests
OSFV (`open-source-firmware-validation`) and `veraison-schemes`. TF-M (RSE)
stays at RD-INFRA-2025.07.03.

```sh
mkdir rd-infra && cd rd-infra
repo init -u https://github.com/3mdeb/infra-refdesign-manifests -m pinned-rdv3-drtm.xml --depth=1
repo sync -c -j $(nproc) --fetch-submodules --force-sync --no-clone-bundle
```

### 2. Patch tf-a, edk2, edk2-platforms, tf-a-tests, build-scripts, container-scripts, tf-m, trusted-services and hafnium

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
PLAT_ENABLE_TPM_SP=1 PLAT_ENABLE_DRTM=1 ./build-scripts/build-test-uefi.sh -p rdv3 all
```

`PLAT_ENABLE_TPM_SP=1` builds the Trusted Services fTPM SP, packages it into
the FIP next to StMM, and builds TF-A with `NRD_TPM_SP=1` and EDK2 with the
TCG2 stack. `PLAT_ENABLE_DRTM=1` adds the DRTM service to TF-A. The TPM SP
can also be built on its own, without DRTM. The TPM SP also provisions an EK
certificate signed by the test CA in `keys/` (`PLAT_FTPM_EK_CA_DIR=` empty
disables it, or points to another CA directory with `ek-ca.key` and
`ek-ca.crt`).

UEFI negotiates FF-A v1.2 with the SPMC (`PLAT_FFA_VERSION`, default
`0x00010002`). Hafnium fixes the FF-A version of the normal world at its
first FF-A call, so the OS must ask for the same version: Linux 6.15 and
later (the Ubuntu 26.04 image, Linux 7.0) ask for v1.2, Linux 6.12 (the
Debian 13 image) for v1.1. For Debian build with
`PLAT_FFA_VERSION=0x00010001`; with a mismatch the kernel's FF-A driver
fails to probe (`FFA_VERSION` refused) and there is no TPM.

The Trusted Services build fetches Mbed TLS, ms-tpm-20-ref and its other
dependencies with git at configure time (network access), and needs
`pyelftools` (the container-scripts patch installs it). After a change of
`patches/trusted-services/`, remove `trusted-services/build/ftpm` (the build
directory, also the fetched sources), so that ms-tpm-20-ref is fetched and
patched again.

### 5. Build the Ubuntu image with the DRTM kernel

On a Linux host with docker, in a work directory on a local file system (not
a virtiofs/9p share):

```sh
drtm-poc/scripts/build-drtm-ubuntu-image.sh drtm-image-ubuntu
drtm-poc/scripts/add-guest-tools.sh drtm-image-ubuntu/ubuntu-26.04-server-cloudimg-arm64.raw
```

The first script downloads the Ubuntu 26.04 server cloud arm64 image
(`release-20261212`, Linux `7.0.0-48-generic`), converts it to a raw image
of 8 GiB and rebuilds its kernel from the Ubuntu sources with the DRTM
patches (`kernel/drtm-patches-7.0`). The image boots the rebuilt kernel by
default; the root password is `ubuntu`, cloud-init is disabled. The second
adds tpm2-tools offline. A downloaded image can be given with
`IMAGE=<file.img>`. See [Ubuntu 26.04 image with the DRTM
kernel](#ubuntu-2604-image-with-the-drtm-kernel).

The Debian 13 image (Linux 6.12, firmware with `PLAT_FFA_VERSION=0x00010001`)
is still supported, see [One-shot: Debian image with the DRTM
kernel](#one-shot-debian-image-with-the-drtm-kernel).

### 6. Boot on the FVP

```sh
cd model-scripts/rdinfra
export MODEL=/path/to/FVP_RD_V3/models/Linux64_GCC-9.3/FVP_RD_V3
./distro.sh -p rdv3 -d ../../drtm-image-ubuntu/ubuntu-26.04-server-cloudimg-arm64.raw
```

The OS console is on telnet (telnet port may change per model invocation
if not using headless mode `-j` in `distro.sh` command, check model log to
determine the port). The EDK2 firmware and OS console is on
`terminal_ns_uart0` and TF-A firmware debug log is on `terminal_sec_uart`.

Log in as `root` with the `ubuntu` password. The DRTM kernel boots by default
(`/boot/vmlinuz-7.0.0-48-generic`; Ubuntu's is
`/boot/vmlinuz-7.0.0-48-generic.ubuntu`).

To restart, stop the model and run the `distro.sh` command again:

```sh
# kill existing model process
kill `pgrep FVP_RD_V3`
./distro.sh -p rdv3 -d ../../drtm-image-ubuntu/ubuntu-26.04-server-cloudimg-arm64.raw
```

Expected results:

* secure UART: `DRTM service handler: dynamic launch`,  then
  `DRTM: TPM PCR17-22 reset and DCE measured (locality 4)` (debug TF-A);
* kernel log: `DRTM: launch completed`;
* `/sys/class/tpm/tpm0/pcr-sha384/17` and `18` hold the DRTM measurements;
  the SHA-1 and SHA-256 banks of PCR 17/18 are capped (extended with a zero
  digest), so they match no DRTM Event Log.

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

1. Build the image of step 5 (it boots the DRTM kernel by default and has
   tpm2-tools), with the model stopped:

   ```sh
   drtm-poc/scripts/build-drtm-ubuntu-image.sh drtm-image-ubuntu
   drtm-poc/scripts/add-guest-tools.sh drtm-image-ubuntu/ubuntu-26.04-server-cloudimg-arm64.raw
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
   export RDV3_DISK_IMAGE=$PWD/../drtm-image-ubuntu/ubuntu-26.04-server-cloudimg-arm64.raw
   scripts/rdv3-fvp.sh start
   FIRME_ATTESTATION_IAK=$PWD/iak.pem CONFIG=arm-rdv3-fvp-drtm-ubuntu \
       RTE_IP=127.0.0.1 SNIPEIT_NO=1 scripts/run.sh firme-attestation
   ```

   The suite waits for the boot (up to an hour on the FVP) and for the DRTM
   launch, and FAT003.001 restarts the model with the same environment. All
   nine tests pass; the logs are in `logs/arm-rdv3-fvp-drtm-ubuntu/`.
   `scripts/rdv3-fvp.sh stop` stops the model.

   The model's telnet port takes one connection: start the model again for
   every run, or pass `-v RDV3_FVP_RESTART:True` to `scripts/run.sh` to have
   the suite start it, and follow the console with `tail -f` on the UART log
   that `start` prints instead of connecting with telnet.

   OSFV has a platform config per image on top of `arm-rdv3-fvp-drtm`
   (meta-trenchboot's image): `arm-rdv3-fvp-drtm-ubuntu` for the Ubuntu
   26.04 image and `arm-rdv3-fvp-drtm-debian` for the Debian 13 image of
   step 5 (`INSTALL=default`, firmware built with
   `PLAT_FFA_VERSION=0x00010001`). The same `CONFIG` runs the `arm-drtm`
   suite (`scripts/run.sh arm-drtm`); its tests of a boot without the
   launch and of DRTM_GET_ERROR/SET_ERROR/CLOSE_LOCALITY skip on these
   images (GRUB, no securityfs files for those functions).

## TPM secure partition (Trusted Services fTPM SP, CRB over FF-A)

The TPM is the Trusted Services fTPM secure partition: the MS TPM 2.0
reference implementation (ms-tpm-20-ref `e9fc7b89`, the revision Trusted
Services pins, with Mbed TLS 3.6 as its crypto library) in an S-EL0
partition (FF-A ID `0x8002`, UUID `17b862a4-1806-4faf-86b3-089a58353861`)
under the Hafnium SPMC at S-EL2. It has its own memory, which Hafnium
isolates from the Normal world, from StMM and from BL31's data; BL31 keeps
only the DRTM service.

The interface is the TCG CRB with the Arm FF-A start method (TCG ACPI start
method 15, Arm DEN0138): the caller writes the command into the CRB of its
locality, sets START and sends `TPM_FUNC_START` (`0x0f000201`) to the SP as
an FF-A direct request; the SP runs the command and clears START. The SP
gates the localities on the FF-A source of the request:

* Normal world endpoints (EDK2, Linux): locality 0
  (`CFG_FTPM_MAX_LOCALITY`, up to 3 possible), in the CRB pages at
  `0xF7400000` (Non-secure, one page per locality 0-3);
* locality 4: only the SPMD logical partition of BL31 (FF-A ID `0xFFC0`),
  in a CRB page at `0xF7404000` that is Secure, so the Normal world can
  neither see nor write it. The D-CRTM hash sequence (`_TPM_Hash_Start`,
  `_TPM_Hash_Data`, `_TPM_Hash_End`) is a locality 4 request too (the
  `HASH_START`, `HASH_DATA` and `HASH_END` bits of `TPM_LOC_CTRL`). A Normal
  world caller cannot send FF-A messages with the ID of a logical partition.

This is PoC code: the TPM NV state is volatile (`CFG_FTPM_VOLATILE_NV`, no
secure storage SP), so the TPM is manufactured on every cold boot and the
SRK changes each boot. The EK stays the same across boots: on RD-V3 the
endorsement seed comes from the RSE hardware unique key, see
[Endorsement seed](#endorsement-seed-tf-a-0033-tf-m-0001-trusted-services-0004).

### Boot

1. BL2 loads Hafnium (BL32), its manifest (TOS_FW_CONFIG) and the SP
   packages (StMM, TPM SP) from the FIP, and measures BL32, the manifest and
   the TPM SP into the RSE (`SECURE_RT_EL1_SPMD`, `TOS_FW_CONFIG` and
   `FTPM_SP`, slots 17-19, TF-A 0034).
2. BL31 fills the handoff page (`0xF7405000`, Secure, shared by BL31 and
   the SP only): the endorsement seed from the RSE HUK, a 64-byte entropy seed (RNDR,
   else the RSE random number service), and whether the SP may use RNDR. The
   handoff is how the SP gets entropy without a TRNG driver; the SP mixes in
   RNDR when FEAT_RNG is there.
3. Hafnium starts the SP. The SP takes the handoff, manufactures the TPM
   (PCR banks SHA-1, SHA-256 and SHA-384, the ms-tpm-20-ref default),
   provisions the EK certificate and the
   firmware AK (`TPM2_Startup` .. `TPM2_Shutdown`, then `_TPM_Init`), writes
   the SHA-256 of the EK and AK public areas into the handoff page, and
   waits for requests. `TPM2_Startup` is left to EDK2
   (`CFG_FTPM_DEFER_STARTUP`), which measures its boot into the TPM.
4. The SPMD logical partition of BL31 checks the handoff page (the SP sets
   its `SP_DONE` flag) and the CRB layout of locality 4, and measures the EK
   and AK digests into RSE slots 15 and 16 (`FTPM_EK`, `FTPM_AK`), locked
   (TF-A 0032).

Secure UART: `TPM SP: handoff with entropy from ...`, the SP log
(`Handoff from EL3: EPS given, ...`,
`Endorsement Primary Seed from the platform`, `EK certificate (ECC P-384) in
NV index 0x1c00016, <n> bytes`, `AK (ECDSA P-384, restricted) at persistent
handle 0x81010100`, `Locality 4 for endpoint 0xffc0, localities 0-0 for the
others`; `TRACE_LEVEL_INFO`, through `FFA_CONSOLE_LOG` and Hafnium), then `TPM SP: FTPM_EK measured into RSE slot 15`,
`TPM SP: FTPM_AK measured into RSE slot 16` and
`TPM SP: ready, locality 4 for SPMD LP 0xffc0`.

### Memory layout (`NRD_TPM_SP=1`)

| Region                         | Base         | Size     | PAS    |
|--------------------------------|--------------|----------|--------|
| TPM SP (image, heap, stacks)   | `0xF6C00000` | 4 MB     | Secure |
| BL31 (moved out of SRAM)       | `0xF7000000` | 4 MB     | Root   |
| CRB, localities 0-3            | `0xF7400000` | 16 KB    | NS     |
| CRB, locality 4                | `0xF7404000` | 4 KB     | Secure |
| Handoff page (BL31 to the SP)  | `0xF7405000` | 4 KB     | Secure |

All are in `NRD_CSS_CARVEOUT_RESERVED`, outside the DRAM that UEFI reports
to the OS (ends at `0xF3000000`). BL31 no longer fits in SRAM with the
SPMD logical partition (`NRD_BL31_IN_DRAM`, default with `NRD_TPM_SP=1`).
The SPMC manifest gives the SP its memory and device regions, and takes the
TPM regions out of its `ns-memory` ranges.

### EDK2 FF-A version (edk2 0001, edk2-platforms 0006, build-scripts 0006)

`gArmTokenSpaceGuid.PcdFfaVersion` (default `0x00010002`, v1.2) is the FF-A
version the normal world firmware negotiates: MmCommunicationDxe (StMM)
asked for v1.1, the TPM SP library for v1.1 too. Hafnium, an SPMC before
FF-A v1.3, fixes the version of the normal world at its first FF-A call
other than `FFA_VERSION`, so UEFI decides the version the OS gets; an OS
asking for another one gets `NOT_SUPPORTED`. Linux 6.15 and later ask for
v1.2. `EDK2_FFA_VERSION` sets the PCD, the build option
`PLAT_FFA_VERSION=0x00010001` builds UEFI for Linux 6.12 (Debian 13).

### Hafnium patches

| Patch | Content |
| ----- | ------- |
| 0001  | `FFA_FEATURES` reports the FF-A v1.2 interfaces with arguments or results in x8-x17 (`FFA_PARTITION_INFO_GET_REGS_64`, `FFA_MSG_SEND_DIRECT_REQ2/RESP2_64`) only to callers that negotiated v1.2. The TF-A SPMD returns only x0-x7 to a normal world below v1.2; Linux 6.12 (v1.1) used `FFA_PARTITION_INFO_GET_REGS` because it was reported and lost the TPM SP's UUID. Kernel patch 0024 avoids the same on the Linux side |

### Trusted Services patches

| Patch | Content |
| ----- | ------- |
| 0001  | `tpm_crb_ffa`: report the error of a failed start request in x4, as DEN0138 defines |
| 0002  | TPM provider: run commands at the locality of the request, and the D-CRTM hash sequence (`_TPM_Hash_Start/Data/End`) at locality 4 |
| 0003  | TPM provider: gate the localities on the FF-A source; locality 4 only for one endpoint (`CFG_FTPM_DRTM_ENDPOINT_ID`) |
| 0004  | ms-tpm-20-ref: a platform Endorsement Primary Seed (`_plat__GetEPS()`, patch applied to the fetched ms-tpm-20-ref) |
| 0005  | the `rdv3-sp` deployment: handoff from BL31 (EPS, entropy, EK/AK digests), volatile NV, deferred `TPM2_Startup`, EK certificate and firmware AK provisioning, signed by the test CA (`CFG_FTPM_EK_CA_KEY/CERT`) |
| 0006  | `elf_segments_to_manifest.py`: accept pyelftools 0.31 or later (upstream TF-RMM needs 0.32 or later in the same container) |
| 0007  | SP environment: `CFG_SP_SET_RW_PERM`, the SP sets its data read-write with `FFA_MEM_PERM_SET` on entry (Hafnium maps an S-EL0 SP read-only executable) |
| 0008  | `rdv3-sp`: boot under Hafnium: no image memory regions in the manifest (Hafnium refuses regions within the load range), `entrypoint-offset` 0x2000 (sptool `--img-offset`), the manifest as boot information in X0 |
| 0009  | `rdv3-sp`: the volatile NV backend keeps the committed NV image in RAM (ms-tpm reloads it in `_TPM_Init()`; dropping it lost the manufactured state) |
| 0010  | ms-tpm-20-ref patch: `BnFromMbed()` converts only the significant limbs of an Mbed TLS bignum (the ECP arithmetic over-allocates; P-384 keys put the TPM into failure mode) |
| 0011  | `rdv3_ftpm.dts.in`: non-secure interrupts queued while the SP runs (signaled ones leave the SP preempted: EDK2 gets `FFA_INTERRUPT`, later requests `FFA_BUSY`) |
| 0012  | CRB start request: goIdle/cmdReady of `TPM_CRB_CTRL_REQ` acknowledged (Linux 7.0 `tpm_crb` sends the start request for them; without this its probe fails with -8, `INV_CRB_CTRL_DATA`) |

### Sources

```sh
trusted-services  upstream c9865ee36a2f0e4a48f01cee731a36b2bf8c2216 + patches/trusted-services/ (12 patches)
  fetches         ms-tpm-20-ref e9fc7b89d865536c46deb63f9c7d0121a3ded49c, Mbed TLS 3.6.5
tf-a              upstream 808ea37123928aa73b0e240559297e84e59463bd + patches/tf-a/ (36 patches)
rmm               upstream 2daea41fca407d18a9e56e8e64482c1912972504 (no patches)
tf-a-tests        upstream 272b8ce49111b6e7ac730faff726d2d057db4617 + patches/tf-a-tests/ (3 patches)
edk2              RD-INFRA-2024.12.20 + patches/edk2/              (2 patches)
edk2-platforms    RD-INFRA-2025.07.03 + patches/edk2-platforms/    (7 patches)
build-scripts     RD-INFRA-2025.07.03 + patches/build-scripts/     (6 patches)
container-scripts RD-INFRA-2024.12.20 + patches/container-scripts/ (2 patches)
tf-m              RD-INFRA-2025.07.03 + patches/tf-m/              (1 patch)
hafnium           bd2fc0e099a19a8af300d36cb3d092b3919b3ca8 (RD-INFRA pin) + patches/hafnium/ (1 patch)
```

tf-a is upstream TF-A (`git.trustedfirmware.org/TF-A/trusted-firmware-a`,
`integration` on 2026-12-01) with its submodules. The upstream FIRME
reference code (the attestation service with RD-V3's RSE backend) is in that
version. rmm is upstream TF-RMM `main`, which needs no RMM-EL3 compatibility
mode (`RMM_V1_COMPAT`). tf-a-tests is upstream `master` with the three
RD-INFRA-2024.12.20 commits for RD-V3 (build fixes and the RD-V3 test
exclusions). trusted-services is upstream `integration` (2026-12-14). The
tf-a series has these parts:

| Patches   | Origin                          | Content |
| --------- | ------------------------------- | ------- |
| 0001–0009 | RD-INFRA fork, cherry-picked    | RD-V3 commits upstream lacks: SMMUv3, BL31 size and stack, graceful reset, CPER buffer range, RSE comms embed protocol with RME, PCIe layout from SDS, GPC on the PCIe SMMUs |
| 0010–0012 | this PoC, for the upstream base | BL31 translation tables on every RD-V3 variant, revert of the switch to SFCP for the AP to RSE calls, blocking MHU wait between the transfers of a reply |
| 0013–0016 | this PoC, DRTM                  | SMMU save and restore, DRTM fixes, generic PCR hooks |
| 0017      | this PoC, TPM SP                | rdv3: the TPM SP (`NRD_TPM_SP`): memory map, SPMC manifest and tb_fw_config entries, BL31 in DRAM, handoff page, SPMD logical partition that sends CRB commands and the D-CRTM hash sequence at locality 4 |
| 0018–0025 | this PoC, DRTM                  | RD-V3 DRTM support, NS DRAM in the DRTM address map, DEN0113 event data, DCE, debug/lifecycle and unused-bank measurements, the DRTM measurements as TPM commands to the SP |
| 0026–0029 | this PoC, FIRME attestation     | FIRME attestation service enabled on RD-V3 with `ENABLE_RMM=1`, RD-V3 carveout for the `RMM_RESERVE_MEMORY` SMC, `CPTR_EL3.TTA` in `SMCCC_ARCH_FEATURE_AVAILABILITY`, the RMM platform token fetched whole from the RSE and returned in hunks (upstream TF-RMM boot) |
| 0030      | this PoC, DRTM evidence         | `DRTM_PRINT_EVENT_LOG`: the DRTM Event Log of each launch printed on the secure UART for the verifier |
| 0031      | this PoC, FIRME attestation     | rdv3: an OP_CONFLICT retry of `PAT_GET` (RSE request pending) redoes the RSE call with the challenge of the request instead of an empty one |
| 0032      | this PoC, EK and AK binding     | rdv3: BL31 extends RSE slots 15 (`FTPM_EK`) and 16 (`FTPM_AK`) with the SHA-256 the TPM SP reports and locks them, so every platform token binds the EK and the AK without credential activation |
| 0033      | this PoC, EK stability          | rdv3: the TPM SP endorsement seed is HKDF-SHA256 of the RSE HUK (`rse_huk_derive()`, label `TF-A RD-V3 TPM SP EPS v1`), so the EK and the AK are the same on every boot |
| 0034      | this PoC, TPM SP measurement    | rdv3: BL2 measures the SPMC, its manifest and the TPM SP package into RSE slots 17-19 |
| 0035      | this PoC, FF-A in Linux         | rdv3: DRAM2 declared as `ns-memory` in the SPMC manifest; Linux puts its FF-A RX/TX buffers there and Hafnium refuses `FFA_RXTX_MAP` for memory it does not know (no FF-A, no TPM in Linux) |
| 0036      | this PoC, FF-A in Linux         | rdv3: the SPMC manifest declares FF-A v1.2, the version Hafnium implements; with v1.1 the SPMD zeroes x8-x17 of SPMC responses to a v1.2 normal world, which truncates `FFA_PARTITION_INFO_GET_REGS` (Linux 7.0 saw the TPM SP UUID as `17b862a4-1806-4faf-0000-000000000000`: no TPM) |

Each fork patch names its RD-INFRA-2025.07.03 commit in its message. The
SFCP revert is needed because the RD-INFRA RSE speaks only the RSE comms
protocol. The MHU patch fixes the realm attestation key request of the
RMM, which failed with `mhu_receive_data err=-6`. With the platform token
patch, BL31 waits for the whole token, and the RMM prints no error for each
retry while the RSE signs it. build-scripts patch 0001 adds
`PLAT_ENABLE_TPM_SP` (the Trusted Services build, `build-trusted-services.sh`,
the SP package in the FIP and its certificate) and `PLAT_ENABLE_DRTM`; 0003
adapts the scripts to upstream TF-A, TF-RMM and tf-a-tests (output paths,
tool paths, mbedTLS from TF-A's `contrib/mbed-tls`, `ENABLE_FEAT_RME` and
`ENABLE_RMM`, the RMM built with `RMM_EL3_COMPAT_RESERVE_MEM=OFF` so that its
memory, including the 16MB granule tracking array, comes from the TF-A
carveout, upstream TF-A option names for the tf-a-tests build,
`PLAT_TFTF_TESTS`), and 0004 signs the EK certificate with the drtm-poc test
CA. 0005 builds TF-A with `DRTM_PRINT_EVENT_LOG=1` when DRTM is enabled
(`PLAT_DRTM_PRINT_EVENT_LOG=0` to disable). The container-scripts patches
clone dtc over HTTPS (`git://git.kernel.org` is often blocked) and install
`pyelftools`, which upstream TF-RMM and Trusted Services need. The tf-m
patch lets the AP use the RSE crypto service's key derivation from the HUK,
which TF-A 0033 needs (RD-V3 RSE only).

The patch series are `git format-patch` output on top of the revisions the
RD-V3 DRTM manifest pins. In a repo checkout that also has `drtm-poc` and
`trusted-services` (top level, next to `tf-a`), apply them with:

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
git clone https://git.trustedfirmware.org/TS/trusted-services.git
git -C trusted-services checkout c9865ee36a2f0e4a48f01cee731a36b2bf8c2216
```

### Build (in the rdinfra container)

```sh
PLAT_ENABLE_TPM_SP=1 ./build-scripts/build-test-uefi.sh -p rdv3 all
```

This builds the SP (`deployments/ftpm/config/rdv3-sp`), packages it with
`sptool` into `ftpm.pkg` and adds it to the FIP (with its certificate), and
passes `NRD_TPM_SP=1` to TF-A and `-D EDK2_ENABLE_TPM_SP=TRUE` to EDK2. TF-A
needs the S-EL2 SPMC (`SPD=spmd SPMD_SPM_AT_SEL2=1`, the RD-V3 default with
Hafnium and StMM). On the EDK2 side that adds:

* the TPM2 ACPI table (start method 15, with the SP's FF-A ID `0x8002` in
  the start method parameters) and an `MSFT0101` device (`TPM0`) for the OS,
* `Tpm2DeviceLibCrbFfa` (SgiPkg), the TPM2 device library for the CRB/FF-A
  interface (`FFA_MSG_SEND_DIRECT_REQ` from EL2/EL1 to the SP, through its
  own SMC helper: `ArmCallSmc()` returns x0-x3 only and the TPM service
  status is in x4; patch 0005), and the CRB pages of localities 0-3 in the
  PEI/DXE MMU map,
* the TCG2 stack (`SgiPkg/TpmSp.dsc.inc`): TpmSpConfigPei (TPM 2.0
  device selection, replaces Tcg2ConfigPei which defaults to TPM 1.2), Tcg2Pei
  (TPM2_Startup, firmware measurements), Tcg2Dxe (EFI_TCG2_PROTOCOL, event
  log handed to Linux) and Tcg2ConfigDxe (Device Manager > TCG2
  Configuration). TpmSpConfigPei sets `PcdActiveTpmInterfaceType` to CRB
  (edk2-platforms 0007), and Tcg2ConfigDxe treats the active CRB as
  supported even though the TPM SP leaves the PTP interface identifier
  register zero (edk2 0002, for any CRB started by an Arm SMC or FF-A
  call), so the menu shows the interface as "PTP CRB" instead of
  "Unknown".

`PcdTpm2HashMask` is `0x7` (SHA1/SHA256/SHA384) and those three hash
instances are linked: the ms-tpm-20-ref of Trusted Services allocates all
three banks at manufacture. A bank the TPM allocates but `PcdTpm2HashMask`
leaves out makes Tcg2Pei reallocate the banks and reset the platform, which
loops forever with volatile TPM state (the TPM is manufactured again on
every boot). Every firmware event is therefore also measured into the SHA-1
bank. Do not change the PCR banks in the TCG2 menu for the same reason. The
DRTM measurements use only the SHA-384 bank; BL31 caps PCR 17/18 of the
SHA-1 and SHA-256 banks.
Measured boot: `DxeTpm2MeasureBootLib` in SecurityStubDxe measures loaded
PE/COFF images (PCR 2/4) and the GPT (PCR 5); `DxeTpmMeasurementLib`
lets other DXE drivers log measurements. TCG2 physical presence requests
from the TCG2 menu are not processed (ArmPkg PlatformBootManagerLib does not
call Tcg2PhysicalPresenceLibProcessRequest).

### Test

The kernel needs the CRB over FF-A driver (`tpm_crb_ffa`, upstream Linux,
not in 6.12): the DRTM kernel has it (`kernel/drtm-patches/0022`,
`CONFIG_ARM_FFA_TRANSPORT=y`, `CONFIG_TCG_ARM_CRB_FFA=y`). The stock Debian
6.12 kernel has no FF-A start method and does not find the TPM (`tpm_crb
MSFT0101:00: cmdReady timed out`; systemd then waits 90 s for
`dev-tpmrm0.device`). The FF-A driver of Linux needs its RX/TX buffers in
memory Hafnium knows as normal world memory (tf-a 0035); otherwise
`ARM FF-A: failed to register FFA RxTx buffers`, and the secure UART shows
`send page is invalid`.

* Secure UART: `TPM SP: ready, locality 4 for SPMD LP 0xffc0` during BL31
  setup.
* Linux: `ffa-crb ...: ABI version <major>.<minor>`, `/dev/tpm0` and
  `/dev/tpmrm0`;
  `/sys/class/tpm/tpm0/pcr-sha384/0` holds the firmware measurements.

Built and verified on the FVP with the Ubuntu 26.04 image (Linux 7.0, FF-A
v1.2): BL31 measures `FTPM_EK` and `FTPM_AK` into the RSE and resets and
extends PCR 17-22 at locality 4 for the DRTM launch, and Linux binds
`tpm_crb` over FF-A (`ffa-crb arm-ffa-2: ABI version 1.0`) and uses
`/dev/tpm0` and `/dev/tpmrm0`. Linux 7.0 needs tf-a 0036 (the SPMC is FF-A
v1.2, so the SPMD passes the partition descriptors in x8-x17) and
trusted-services 0012 (`tpm_crb` sends the start request for goIdle and
cmdReady too).

---

# DRTM (TF-A BL31)

`PLAT_ENABLE_DRTM=1` builds TF-A with `DRTM_SUPPORT=1` (experimental in TF-A).
Use it together with `PLAT_ENABLE_TPM_SP=1`:

```sh
PLAT_ENABLE_TPM_SP=1 PLAT_ENABLE_DRTM=1 ./build-scripts/build-test-uefi.sh -p rdv3 all
```

RD-V3 platform hooks (`plat/arm/board/neoverse_rd/platform/rdv3/rdv3_drtm.c`):

* address map: DLME/arguments must be in NS DRAM1 (`0x80000000`-`0xF4000000`)
  or DRAM2 (`0x8080000000`, 6 GB); the DRTM address map is the BL31 mmap
  plus NS DRAM1 and DRAM2 as normal write-back memory;
* DMA protection: complete protection only, over the four PCIe IO
  virtualization SMMUs (`0x280000000 + n * 0x8000000`). PoC: the FVP RoS
  virtio-mmio devices are not behind an SMMU and are not reported;
* TPM features: firmware hashing with the Event Log algorithm. With
  `NRD_TPM_SP=1` it defaults to SHA-384 (`MBOOT_TPM_HASH_ALG ?= sha384`,
  DEN0113 R48000: SHA-384 is required when the TPM implements it); override
  with `MBOOT_TPM_HASH_ALG=sha256`. The DRTM Event Log buffer is 2 KB;
* errors: kept in RAM (lost on cold boot). Upstream TF-A ends DRTM
  remediation with a panic.

TPM wiring: the DRTM core calls the weak hooks `plat_drtm_tpm_reset_pcrs`,
`plat_drtm_tpm_extend` and `plat_drtm_tpm_cap_unused_banks`. On RD-V3 BL31
sends TPM commands to the TPM SP as the SPMD logical partition (FF-A ID
`0xFFC0`), through the Secure CRB of locality 4 (`rdv3_tpm_sp.c`):

* reset: `TPM2_PCR_Reset` is never allowed for the DRTM PCRs
  (`TPM_RC_LOCALITY`, 0x907). The TCG model resets them with the locality 4
  `_TPM_Hash_Start`/`_TPM_Hash_Data`/`_TPM_Hash_End` sequence. The reset hook
  only arms the sequence, and the DCE measurement of PCR 17 (DEN0113 4.8.2)
  runs it: `_TPM_Hash_Data` with `DCE_digest`, so that `_TPM_Hash_End`
  resets PCR 17-22 and extends PCR 17 of every bank with the bank's hash of
  `DCE_digest`, which is the DCE event of the DRTM Event Log;
* cap: BL31 reads the allocated banks (`TPM2_GetCapability(TPM_CAP_PCRS)`)
  and extends PCR 17/18 of every bank but the Event Log's with a zero digest,
  so that no other bank holds a value the Event Log does not describe;
* extend: every later DRTM Event Log digest is a `TPM2_PCR_Extend` at
  locality 4 (empty password session for the PCR) into the bank of its
  algorithm.
  The DRTM Event Log has one algorithm, the firmware hash algorithm
  advertised in the DRTM TPM features (`plat_drtm_get_tpm_features()`,
  SHA-384 on RD-V3). The launch fails if a TPM command fails. That bank of
  PCR 17/18 equals a replay of the DRTM Event Log from zero. The OS at
  locality 0 can neither reset nor extend them, and cannot reach the Secure
  CRB of locality 4.

Expected on the secure UART after a dynamic launch:
`DRTM: TPM PCR17-22 reset and DCE measured (locality 4)`, then, with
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
components (claim 2399: RSE, AP BL1/BL2, BL31, RMM, and with the TPM SP
the SPMC, its manifest and the TPM SP, ...). The Non-secure
instance of the service uses `rse_initial_attest_get_token()`, the Realm
instance the delegated attestation.

The PAT vouches for the firmware, but not for what the DRTM launched. The
DRTM measurements are in PCR 17/18 (SHA-384 bank) of the TPM SP. The
evidence binds both:

```text
verifier nonce N
  -> TPM2_Quote(PCR 17/18, qualifying data N), signed by the AK
       AK certified by the EK (credential activation)
       EK certified by the EK CA (EK certificate in NV 0x01C00016, by the
       TPM SP)
  -> FIRME_ATTEST_PAT_GET(challenge = SHA-384(quote.msg || quote.sig))
       signed by the RSE IAK; software components include BL31, which
       implements the DRTM service (DCE), the SPMC, its manifest and the
       TPM SP (FTPM_SP), which run the TPM, and FTPM_EK, the EK that BL31
       measured into the RSE at boot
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

### Firmware AK (TF-A 0032, Trusted Services 0005)

The credential activation needs a round trip with the verifier between the
keys and the quote, which a background-check verifier (Veraison, OSFV's FIRME
attestation tests) has no room for, and an AK the guest creates is new on
every boot (it is not a primary key). The TPM SP therefore also creates the
AK at boot, after the EK certificate:

* `TPM2_CreatePrimary` in the endorsement hierarchy: ECC NIST P-384,
  SHA-384 name, ECDSA-SHA384, fixedTPM, fixedParent, sensitiveDataOrigin,
  userWithAuth, restricted and sign, empty auth and policy;
* `TPM2_EvictControl` (owner auth, still empty then) to the persistent handle
  `0x81010100` (`FTPM_AK_HANDLE`) of the owner range: platform auth may only
  make platform hierarchy objects persistent. The OS can evict the AK, but
  cannot put another key there that slot 16 vouches for;
* SHA-256(AK `TPMT_PUBLIC`) written into the handoff page; BL31 extends
  RSE slot 16 with it and locks it, reported as the `FTPM_AK` software
  component (secure UART: `TPM SP: FTPM_AK measured into RSE slot 16`).
  The SP has no RSE access of its own; BL31 trusts the digest because BL2
  measured the SP and only BL31 and the SP can write the handoff page.

The guest quotes with that AK (`firme-tpm-evidence.sh fw-keys` or
`evidence`), and the verifier checks that the token's `FTPM_AK` component
measures the AK of `ak.pub`, a restricted signing key, which the TPM only
lets sign TPM-generated structures such as the quote. The token alone then
binds the quote to the platform, and the IAK is the only trust anchor. The
RSE runtime has to let the AP extend slot 16, as it does slot 15.

The quote is the same evidence a discrete TPM would give. The PAT adds that
the DRTM service runs in the BL31 the RSE measured and the TPM in the SP
and SPMC the RSE measured, which is what makes the firmware TPM
trustworthy. The PAT is fresh because the quote it
is bound to carries the verifier nonce.

The challenge alone only shows that the PAT was made after the quote, not
that both come from the same platform: a quote of one machine could be
passed to `PAT_GET` on another. The `FTPM_EK` component closes that: the
TPM SP creates the EK at boot and reports SHA-256(EK `TPMT_PUBLIC`), and
BL31 extends RSE measurement slot 15 with it and locks it (secure UART:
`TPM SP: FTPM_EK measured into RSE slot 15`). The token reports the slot
as SHA-256(32 zero bytes || that digest), the RSE extend of an empty slot.
With the IAK signature verified, the EK is bound to the platform by the RSE,
the AK to the EK by the credential activation, and the quote to the AK: the
EK certificate and its CA are no longer needed for that link.

### Endorsement seed (TF-A 0033, TF-M 0001, Trusted Services 0004)

The TPM SP state is in RAM, so the TPM is manufactured on every cold boot. With
a random Endorsement Primary Seed (EPS) the EK, and the AK, a primary of the
endorsement hierarchy, would change on every boot, which a TPM's EK should
not (on the FVP the random source, RNDR, happens to repeat on every run).
With Trusted Services patch 0004, ms-tpm-20-ref takes the EPS from
`_plat__GetEPS()` (`MS_TPM_USE_PLATFORM_EPS`); the SP gives it the seed from
the handoff page, and without one the seed is random.

On RD-V3, BL31 brings the AP-RSE comms up, derives the 64 byte EPS from the
RSE hardware unique key (HUK) with the RSE crypto service and puts it into
the handoff page before the SPMC starts the SP:
HKDF-SHA256 of the HUK with the info `TF-A RD-V3 TPM SP EPS v1`
(`rse_huk_derive()`, `lib/psa/rse_key_derivation.c`). The RSE derives a
subkey of the HUK for the caller's client ID before any derivation, so the
seed is unique to the device and to the AP, the same on every boot, and
never the key an RSE partition derives. The RD-INFRA RSE only lets the AP
export public keys from the crypto service: TF-M patch 0001 also allows the
key derivation functions, with the HUK as the only input key. The secure
UART then shows `TPM SP: handoff with entropy from ... and the EPS` and,
from the SP, `Endorsement Primary Seed from the platform`; with an RSE
without the patch, the derivation fails (`TPM SP: cannot derive the
endorsement seed from the RSE HUK`) and the SP falls back to a random seed
(`No platform Endorsement Primary Seed of 64 bytes, using a random one`).
The label differs from the EL3 fTPM's, so the EK and the AK differ from
those of the EL3 fTPM builds.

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

## EK certificate (TPM SP)

With `CFG_FTPM_EK_CA_KEY` and `CFG_FTPM_EK_CA_CERT` (set by build-scripts
with `PLAT_ENABLE_TPM_SP=1`, from `keys/`), the TPM SP does, after
manufacturing the TPM on every cold boot (Trusted Services 0005,
`ftpm_ek.c`):

* `TPM2_Startup(CLEAR)`;
* `TPM2_CreatePrimary` of the EK with TCG EK Credential Profile 2.5 template
  H-3 (ECC NIST P-384, SHA-384, AES-256-CFB, PolicyB), the template of
  `tpm2_createek -G ecc384`;
* an X.509 v3 EK certificate: empty subject, critical subjectAltName with
  the TPM manufacturer, model and firmware version, keyUsage keyAgreement,
  extKeyUsage `tcg-kp-EKCertificate`, authorityKeyIdentifier of the CA,
  serial number from the hash of the EK;
* the signature with the CA key, loaded with `TPM2_LoadExternal` into the
  NULL hierarchy and used with `TPM2_Sign`, so the SP needs no ECC signing
  or ASN.1 library of its own;
* `TPM2_NV_DefineSpace` (platform hierarchy, `0x01C00016`, the ECC NIST
  P-384 EK certificate index), `TPM2_NV_Write`, `TPM2_NV_WriteLock`;
* `TPM2_Shutdown(CLEAR)` and `_TPM_Init`, so EDK2 still finds an unstarted
  TPM.

The secure UART then shows
`EK certificate (ECC P-384) in NV index 0x1c00016, <n> bytes` (SP log).
A failure is logged and leaves the TPM without a certificate.

The EK is the same on every boot (its seed comes from the RSE HUK, see
[Endorsement seed](#endorsement-seed-tf-a-0033-tf-m-0001-trusted-services-0004)); the
certificate is signed again on every boot. The trust is in the CA, not in a
known EK. The CA private key is in the TPM SP image, so anyone with the
image can issue EK certificates. The EK binding does not depend on it: the
`FTPM_EK` component of the platform token, signed with the RSE IAK, names
the EK of this platform (TF-A patch 0032).

Create a new test CA with `scripts/gen-ek-ca.sh <dir>` and build with
`PLAT_FTPM_EK_CA_DIR=<dir>`.

## Guest and verifier

The FVP guest has no network (the model scripts only add one with a TAP
bridge). Add tpm2-tools and the current guest scripts to the image offline,
with the FVP stopped (needs docker and debugfs, no root):

```sh
scripts/add-guest-tools.sh <image.raw>                 # tpm2-tools + deps, scripts
SCRIPTS_ONLY=1 scripts/add-guest-tools.sh <image.raw>  # scripts only
```

apt resolves `tpm2-tools`, `libtss2-tcti-device0t64` and `xxd` (for the OSFV
tests) for arm64 against the dpkg status of the image in a `debian:trixie`
container, and downloads only the missing packages. The script then installs
them into the image: `guest/install-debs.sh` (apt-get on the local `.deb`
files) runs in a chroot of the root file system, which a privileged container
loop-mounts. The arm64 maintainer scripts run through the host's
`qemu-aarch64` binfmt handler (`qemu-user-static` or `qemu-user-binfmt`
package; it must be registered with the `F` flag, which those packages do), or
natively on an arm64 host. Nothing is left to do in the guest.

Without that handler (or with `INSTALL_DEBS=0`), the packages are only copied
to `/root/drtm-poc/debs`; install them in the guest with
`/root/drtm-poc/install-debs.sh` (OSFV does so when tpm2-tools is missing).
Not `dpkg -i`: `xxd` pulls the `vim` security update, whose upgrade order
plain dpkg gets wrong (`vim` stays unconfigured). `add-guest-tools.sh` and
`install-debs.sh` both repair an image left in that state.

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

or with the firmware AK (TF-A 0032), in one step for one nonce:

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

* the guest flow passed on the FVP with the earlier EL3 fTPM (Debian 13 guest with
  tpm2-tools 5.7, kernel patches `0020` and `0021`): EK certificate, credential
  activation, quote of sha384:17,18, replay of the kernel's DRTM event log
  and the PAT bound to the quote, signed by the CPAK from
  `verify-drtm-evidence.py cpak`. TFTF tests the Non-secure `PAT_GET`:
  `PLAT_TFTF_TESTS=firme-service ./build-scripts/build-test-tf-a-tests.sh -p rdv3 all`;
* OSFV's `firme-attestation` tests (`arm-rdv3-fvp-drtm-ubuntu` platform config, see
  [7. Run the FIRME attestation tests
  (OSFV)](#7-run-the-firme-attestation-tests-osfv)) use the firmware AK with
  the `firme-rdv3` Veraison scheme (`veraison-schemes`), references from the
  first boot (trust on first use), and check the `FTPM_EK` and `FTPM_AK` bindings (TF-A 0032)
  across a restart of the model; the `DLME_EP` event data holds an
  address, so if it differs from boot to boot, the quoted PCR 18 does too and
  the PCR digest reference of one boot does not hold for the next;
* reference values: verify checks the evidence for consistency; the
  expected DRTM event digests and PAT software components of a known-good
  build (`--ref-pcr`, `--ref-component`) are not generated yet;
* all roots are test keys: EK CA, the RSE dummy GUK (so the CPAK), TCI
  mode;
* TPM SP: built and verified on the FVP (see [Test](#test)). The SPMD
  logical partition's direct requests to the SP run with Normal world
  interrupts left to the SPMC (`ns-interrupts-action` of the SP manifest),
  and the CRB copies in Trusted Services use `memcpy` on device memory. The
  entropy handoff takes RNDR (FEAT_RNG, which the FVP has: `TPM SP: handoff
  with entropy from RNDR and the EPS`), else the RSE random number service,
  else a weak counter-based seed, logged.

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

# Ubuntu 26.04 image with the DRTM kernel

`scripts/build-drtm-ubuntu-image.sh [work-dir]` (default
`./drtm-image-ubuntu`):

1. downloads `ubuntu-26.04-server-cloudimg-arm64.img` of
   `release-20261212` (`IMAGE_BUILD`), checks it against `SHA256SUMS`,
   converts it to raw and grows it to 8 GiB (`IMAGE_SIZE`), its root file
   system with it (resize2fs in a privileged container);
2. reads the kernel of the image from `/boot`, a separate ext4 partition
   (XBOOTLDR): `7.0.0-48-generic`, its config, its vmlinuz (Canonical's
   "stubble" device tree loader around an EFI zboot kernel) and the Ubuntu
   source version (`7.0.0-48.48`);
3. rebuilds the kernel (`scripts/build-ubuntu-kernel.sh`) in an
   `ubuntu:26.04` container: source package from Launchpad, checked against
   its `.dsc`, `kernel/drtm-patches-7.0`, the installed config with
   `EFI_ZBOOT=n ARM64_DRTM=y EFI_STUB_DRTM_DEFAULT_AUTO=y ARM_FIRME_ATTEST=y
   ARM_FFA_TRANSPORT=y TCG_ARM_CRB_FFA=y MODULE_ALLOW_BTF_MISMATCH=y`.
   The BTF of the Ubuntu modules is split BTF on top of the BTF of the
   Ubuntu vmlinux, whose type IDs the rebuilt vmlinux does not keep; without
   `MODULE_ALLOW_BTF_MISMATCH` every module load fails with "failed to
   validate module BTF: -22" (and dracut stops at "iscsiroot requested but
   kernel/initrd does not support iscsi", its first modprobe). With it the
   modules load without their BTF (no BPF on module types). The toolchain
   is Ubuntu's own:
   `aarch64-linux-gnu-gcc` 15.2.0-16ubuntu1, `rustc-1.93` with its library
   source, bindgen 0.72.1 and pahole 1.31, as in the config. Ubuntu computes
   the symbol CRCs from DWARF (`CONFIG_GENDWARFKSYMS`), so another compiler
   could change them. The build-time module signing certificate of the
   Ubuntu kernel is taken out of its vmlinuz and trusted next to Canonical's
   keys, so that the installed modules verify;
4. checks the CRCs of the vmlinux exports against
   `/usr/src/linux-headers-7.0.0-48-generic/Module.symvers` of the image;
5. installs the kernel as `/boot/vmlinuz-7.0.0-48-generic` (Ubuntu's kept as
   `.ubuntu`; `INSTALL=poc` only copies it to `/root/drtm-poc`) and the guest
   scripts;
6. sets aside the modules of the drivers built in now (`ffa-core`,
   `ffa-module`, `tpm_crb_ffa`, `tsm_report`) in
   `/root/drtm-poc/ubuntu-modules-built-in`, installs the rebuilt kernel's
   `modules.builtin` and runs depmod, so that modprobe takes them as built
   in. Ubuntu builds `tpm_crb` in and `tpm_crb_ffa` as a module, which
   `tpm_crb` cannot reach: the stock Ubuntu kernel has no TPM over FF-A;
7. `configure-image.sh`: root password `ubuntu`, cloud-init disabled (no
   data source on the FVP), a netplan DHCP configuration (optional), and
   snapd, multipathd, unattended-upgrades and the apt and motd-news timers
   masked.

`SKIP_BUILD=1` reuses the kernel of an earlier run, e.g. for a fresh image.
An Ubuntu kernel package update replaces `/boot/vmlinuz-<release>`.

`kernel/drtm-patches-7.0` is `kernel/drtm-patches` on Ubuntu's 7.0.14:

* 0001-0014, 0017-0021: rebased (`__ASSEMBLER__`, `sysfb_primary_display` in
  place of `screen_info`, the 7.0 linker script, the configfs-tsm report API
  `tsm_report_ops`/`tsm_report_register()`/`struct tsm_report_desc`);
* 0015: `BIT_U32()`/`BIT_U64()` for assembly only (7.0 has them for C);
* 0016: only the `TPM_ALG_*` IDs for the stub (`efi_pool` is in 7.0);
* 6.12's 0022 (the TPM CRB over FF-A backport) is dropped: upstream since
  6.15, without the `DIRECT_REQ2` restriction;
* 0022, 0023: 6.12's 0023 and 0024. 7.0 still registers the FF-A driver of
  `tpm_crb_ffa` on each `tpm_crb` probe. With FF-A v1.2 the
  `PARTITION_INFO_GET_REGS` check is not needed, but keeps the driver right
  for a v1.1 firmware.

Built with the Ubuntu config and verified on the FVP: the DRTM launch
(`DRTM: launch completed`), the DRTM event log in securityfs, the FIRME
driver and the TPM over FF-A v1.2.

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
* `0022`: the TPM CRB over FF-A driver (`tpm_crb_ffa`, `CONFIG_TCG_ARM_CRB_FFA`)
  and the FF-A start method of `tpm_crb` (ACPI TPM2 start method 15),
  backported from upstream Linux for the TPM SP. Only FF-A v1.1 direct
  requests: the FF-A driver of 6.12 negotiates v1.1, so the `DIRECT_REQ2`
  path of upstream is left out.
* `0023`: `tpm_crb_ffa_init()` registers the FF-A driver once. Built in, a
  deferred `tpm_crb` probe called it again and failed with `Driver 'ffa-crb'
  is already registered` (-16).
* `0024`: the FF-A driver uses `FFA_PARTITION_INFO_GET_REGS` only with a
  negotiated FF-A v1.2. 6.12 negotiates v1.1 but used it whenever the SPMC
  reported it (Hafnium does to v1.1 callers too); the TF-A SPMD returns only
  x0-x7 to a v1.1 normal world, the descriptors past x7 were cut, the TPM SP
  got half a UUID and `tpm_crb` stayed deferred (`MSFT0101:00: deferred
  probe pending`, systemd waiting for `dev-tpmrm0.device`).

Build: `ARM64_DRTM=y ARM_FIRME_ATTEST=y ARM_FFA_TRANSPORT=y TCG_ARM_CRB_FFA=y`
on top of the Debian config, default
policy `auto` (`drtm=off|auto|enforce` overrides). `ARM_FIRME_ATTEST` selects
`TSM_REPORTS` and makes `CONFIGFS_FS` built in (a module in Debian; the
exports and CRCs stay the same and modprobe sees it as built in). The build
script applies each patch of the directory once and lists them in
`.extra-patches-applied`, so new patches go on an already built tree.

```sh
SRC=linux-drtm EXTRA_CONFIG="ARM64_DRTM=y EFI_STUB_DRTM_DEFAULT_OFF=n EFI_STUB_DRTM_DEFAULT_AUTO=y ARM_FIRME_ATTEST=y ARM_FFA_TRANSPORT=y TCG_ARM_CRB_FFA=y" \
	OUT_SUFFIX=.drtm scripts/build-debian-kernel.sh <work> <debian config>
```

Install in the guest: `install-rebuilt-kernel.sh /root/drtm-poc/vmlinuz-6.12.107+deb13-arm64.drtm drtm`.
Firmware: `PLAT_ENABLE_TPM_SP=1 PLAT_ENABLE_DRTM=1`.

Expected: UEFI console `EFI stub: DRTM: interface version 1.0`; secure UART
`DRTM service handler: dynamic launch` and
`DRTM: TPM PCR17-22 reset and DCE measured (locality 4)`; kernel
`ffa-crb ...: ABI version ...`,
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

The Debian 13 kernel (Linux 6.12) negotiates FF-A v1.1: build the firmware
with `PLAT_FFA_VERSION=0x00010001` for this image.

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
   kernel as `/boot/vmlinuz-<krel>.debian`. Unset, `INSTALL` stays `default`
   for an image where an earlier run did so, so that a rebuild (e.g. after new
   `kernel/drtm-patches`) also replaces the kernel the image boots;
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
