# image-builder-rhel-automated

Automated pipeline that builds CIS-hardened RHEL images with Red Hat Image Builder
and imports them into Tencent Cloud as custom images.

- **Progress, design and decisions:** [docs/PROGRESS.md](docs/PROGRESS.md)
- Infrastructure (Terraform): [infra/](infra/)
- Pipeline scripts and Ansible playbook: [pipeline/](pipeline/) ([how to run](pipeline/README.md))