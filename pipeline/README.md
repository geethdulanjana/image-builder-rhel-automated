# Stage 1 and 2 pipeline

Runs on the builder CVM. Builds the base qcow2, uploads it to COS, imports it as a
Tencent custom image and waits until it is usable.

    cd /opt/image-pipeline/pipeline
    chmod +x *.sh
    read -rs RH_OFFLINE_TOKEN; export RH_OFFLINE_TOKEN     # paste token, nothing is stored
    export COS_BUCKET=rhel-img-pipeline-1452370164
    cd ansible
    ansible-playbook site.yml -e variant=tke -e dry_run=1  # first run: ImportImage dry run
    ansible-playbook site.yml -e variant=tke               # real run
    ansible-playbook site.yml -e variant=cvm

Re-run after a failed import without rebuilding (the qcow2 is reused when present).
Use `-e skip_build=true` to use an existing qcow2 without the token.

Plain bash (no Ansible): `./build-image.sh build request-rhel9-tke.json /opt/image-pipeline/images`
then `./import-to-tencent.sh run /opt/image-pipeline/images/rhel9-tke-cis-l1-v1.0.0.qcow2`.
## Run through TAT (no shell session)
One-time: store the Red Hat offline token in SSM (console, or `tccli ssm CreateSecret`),
secret name `rhel-img-pipeline-rh-offline-token`, version `v1`. Then either run the TAT
command `<prefix>-run-pipeline` in the console (parameters `variant`, `dry_run`), or:

    export COMMAND_ID=<terraform output tat_command_id> INSTANCE_ID=<builder_instance_id>
    ./tat-invoke.sh tke 1     # dry run
    ./tat-invoke.sh tke 0     # real run

The full log stays on the builder in /var/log/image-pipeline/. TAT keeps only the last 24 KB of output.
