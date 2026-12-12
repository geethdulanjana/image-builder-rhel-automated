# image-builder-rhel-automated

Automated pipeline that builds CIS-hardened RHEL images with Red Hat Image Builder
and imports them into Tencent Cloud as custom images.

- **Overview for management (current state, controls, decisions):** [docs/hardened-image-strategy.md](docs/hardened-image-strategy.md)
- **Progress, design and decisions:** [docs/PROGRESS.md](docs/PROGRESS.md)
- Infrastructure (Terraform): [infra/](infra/)
- Pipeline scripts and Ansible playbook: [pipeline/](pipeline/) ([how to run](pipeline/README.md))
- Golden image (stages 3-5): [docs/stage3-design.md](docs/stage3-design.md)
- Compliance tracking and Satellite: [docs/compliance-tracking-design.md](docs/compliance-tracking-design.md), test Satellite [docs/satellite-test.md](docs/satellite-test.md)
- Release and distribution (stage 6): [docs/release-pipeline-design.md](docs/release-pipeline-design.md)
