# Contributing to YuanRDMA

Thanks for looking. This repository is an open 400G RoCEv2 RDMA NIC — RTL, kernel drivers, the rdma-core provider and the on-board test tooling all live here, and a change can be checked against real hardware before it is merged into a release.

This file covers the mechanical part: how to build, what to send, and what we will ask you for. The larger picture — what is open and what is not, and what we need help with — is in the [README](README.md).

## Before you start

For anything bigger than a typo or a one-line fix, open an issue or start a Discussion first. It saves you writing a patch we cannot merge, and it saves us reviewing one. Small fixes can go straight to a pull request.

If you are reporting a bug, an interop result or want to evaluate hardware, use the issue templates under [`.github/ISSUE_TEMPLATE/`](.github/ISSUE_TEMPLATE/) rather than writing a free-form issue. The templates exist because the environment details are what make a report actionable.

## Building

[INSTALL.md](INSTALL.md) is the full environment guide (currently in Chinese; the commands are language-neutral and the section structure is easy to follow). The short version:

```bash
# check what is missing, install nothing
./deploy/yuanrdma_install.sh --check

# install the system packages this repository needs
sudo ./deploy/yuanrdma_install.sh
```

To produce firmware you need Quartus Prime Pro 26.1.1 **and** a licence to the Altera IP the build instantiates. There is no prebuilt image in this repository, and no way around the licence.

Please open issues in English or Chinese. Both are read by the same engineers.

## What a good pull request looks like

- **One change per pull request.** A retransmission fix and a documentation edit are two pull requests. This is partly review hygiene and partly because the RTL changes are large; mixing them makes the history unreadable.
- **Say what you measured, and how.** Numbers without conditions are not evidence. State the firmware image, the peer NIC, MTU, message size, QP count and the perftest command line — the same discipline section 6 of the README uses. A regression from 353 to 340 Gb/s is only meaningful against a stated baseline.
- **For RTL changes:** run synthesis and timing analysis at minimum before sending, and say what you ran and what it reported. A change that has not been through synthesis will be sent back.
- **For driver and provider changes:** build against the kernel you tested on and say which one it was. The driver is built per `uname -r`; a change that only compiles on 5.15 is fine, but say so.
- **Commit messages:** describe what changed and why, in the imperative. No migration logs, no internal tool names, no references to unpublished material.

## What we will not merge

- Quartus build outputs — `qdb/`, `dni/`, `output_files/` — and any other generated binary. `.gitignore` already excludes them; do not force-add.
- Third-party documents that you do not have the right to redistribute. Specifications and vendor documentation belong to their publishers; link to them instead. `docs/references/README.md` is where those links go.
- Code or RTL carrying a licence we cannot accept under Apache-2.0, or with its original headers stripped. Partner-licensed material stays out of this repository entirely; see section 12 of the README.
- Changes that add a dependency on a proprietary tool other than the Quartus build flow already documented.

## Hardware and evaluation

If your contribution needs a card and you do not have one, ask. We loan evaluation cards to universities, national labs and research groups working on transport architecture, congestion control or retransmission — 30 to 60 days under a short agreement, against a one-page write-up of what you found, negative results included. Write to [sales@yuangrid.com](mailto:sales@yuangrid.com) for the terms.

## Getting an answer

- GitHub issues and Discussions are read by the engineers who write the RTL. There is no separate support queue.
- For commercial enquiries, evaluation cards or pricing: [sales@yuangrid.com](mailto:sales@yuangrid.com).
- For technical discussion that does not fit an issue: [hfli@yuangrid.com](mailto:hfli@yuangrid.com).
- We are in China (UTC+8) and answer email within two business days. If a thread goes quiet for longer, assume it was missed and send it again — that is not rude, it is useful.

## License

By contributing you agree that your contribution is licensed under Apache-2.0, the same terms as the rest of the repository. See [LICENSE](LICENSE).
